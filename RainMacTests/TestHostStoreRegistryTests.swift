// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit
import XCTest
@testable import RainMac

/// Startup sweep of the marker registry (task 1.5 follow-up). Every test uses its own
/// marker directory; every `forIdentifier:` store a test creates is removed in tearDown.
@MainActor
final class TestHostStoreRegistryTests: XCTestCase {
    private var root: URL!
    private var createdStores: [UUID] = []

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-store-registry-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for id in createdStores {
            if await Self.storeExists(id) {
                try? await Self.removeWhenReleased(id)
            }
        }
        createdStores = []
        if let root {
            try? FileManager.default.removeItem(at: root)
            self.root = nil
        }
        try await super.tearDown()
    }

    /// A marker older than the threshold whose process is gone: the store is removed
    /// and the marker deleted.
    func testStaleMarkerWithDeadProcessIsRemoved() async throws {
        let id = UUID()
        createdStores.append(id)
        let value = "stale-\(id.uuidString)"
        do {
            // Scope the store so ARC can release it before the sweep asks WebKit to
            // remove it; the sweep retries while a turn holds the store.
            let store = WKWebsiteDataStore(forIdentifier: id)
            try await Self.seed(cookieValue: value, in: store)
            let before = await store.httpCookieStore.allCookies()
            XCTAssertTrue(before.contains { $0.value == value })
        }
        TestHostStoreRegistry.writeMarker(
            directory: root,
            identifier: id,
            date: Date(timeIntervalSinceNow: -3 * 60 * 60),
            processID: 999_999
        )

        let removed = await TestHostStoreRegistry.sweepStaleStores(
            directory: root,
            isAlive: { _ in false }
        )
        XCTAssertEqual(removed, [id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker(id).path))

        let fresh = WKWebsiteDataStore(forIdentifier: id)
        let after = await fresh.httpCookieStore.allCookies()
        XCTAssertFalse(after.contains { $0.value == value })
    }

    /// A marker younger than the threshold is kept even when the process is gone.
    func testFreshMarkerIsKept() async throws {
        let id = UUID()
        createdStores.append(id)
        let value = "fresh-\(id.uuidString)"
        let store = WKWebsiteDataStore(forIdentifier: id)
        try await Self.seed(cookieValue: value, in: store)
        TestHostStoreRegistry.writeMarker(
            directory: root,
            identifier: id,
            date: Date(),
            processID: 999_999
        )

        let removed = await TestHostStoreRegistry.sweepStaleStores(
            directory: root,
            isAlive: { _ in false }
        )
        XCTAssertTrue(removed.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker(id).path))
        let after = await store.httpCookieStore.allCookies()
        XCTAssertTrue(after.contains { $0.value == value })
    }

    /// A stale marker whose recorded process is this very (live) process is kept.
    func testStaleMarkerWithLiveProcessIsKept() async throws {
        let id = UUID()
        createdStores.append(id)
        let value = "live-\(id.uuidString)"
        let store = WKWebsiteDataStore(forIdentifier: id)
        try await Self.seed(cookieValue: value, in: store)
        TestHostStoreRegistry.writeMarker(
            directory: root,
            identifier: id,
            date: Date(timeIntervalSinceNow: -3 * 60 * 60),
            processID: ProcessInfo.processInfo.processIdentifier
        )

        // Default liveness: kill(pid, 0) against this process.
        let removed = await TestHostStoreRegistry.sweepStaleStores(directory: root)
        XCTAssertTrue(removed.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker(id).path))
        let after = await store.httpCookieStore.allCookies()
        XCTAssertTrue(after.contains { $0.value == value })
    }

    /// A store with no marker is never touched, even while a sweep removes a marked
    /// (here: already nonexistent) store.
    func testStoreWithoutMarkerIsNeverRemoved() async throws {
        let id = UUID()
        createdStores.append(id)
        let value = "unmarked-\(id.uuidString)"
        let store = WKWebsiteDataStore(forIdentifier: id)
        try await Self.seed(cookieValue: value, in: store)
        // Stale, dead marker for a store that does not exist: the sweep runs, skips a
        // removal with nothing to remove, and deletes only the marker.
        let decoy = UUID()
        TestHostStoreRegistry.writeMarker(
            directory: root,
            identifier: decoy,
            date: Date(timeIntervalSinceNow: -3 * 60 * 60),
            processID: 999_999
        )

        let removed = await TestHostStoreRegistry.sweepStaleStores(
            directory: root,
            isAlive: { _ in false }
        )
        XCTAssertTrue(removed.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker(decoy).path))
        let after = await store.httpCookieStore.allCookies()
        XCTAssertTrue(after.contains { $0.value == value })
    }

    /// Two hosted sweeps over the same stale marker: both may attempt the removal,
    /// which is harmless (per-run identifiers are random, so no live run re-marks it).
    /// The store ends up gone, and a marker refreshed between the removal await and
    /// the revalidation — a live owner's write — is kept by both.
    func testConcurrentSweepsRemoveTheStoreAndKeepARefreshedMarker() async throws {
        let id = UUID()
        createdStores.append(id)
        let value = "race-\(id.uuidString)"
        do {
            // Scope the store so only the sweep's reference remains during removal.
            let store = WKWebsiteDataStore(forIdentifier: id)
            try await Self.seed(cookieValue: value, in: store)
            let before = await store.httpCookieStore.allCookies()
            XCTAssertTrue(before.contains { $0.value == value })
        }
        TestHostStoreRegistry.writeMarker(
            directory: root,
            identifier: id,
            date: Date(timeIntervalSinceNow: -3 * 60 * 60),
            processID: 999_999
        )

        // Refresh the marker after a sweeper's successful removal, before it re-checks:
        // that simulates another host whose live owner re-marked the store mid-sweep.
        TestHostStoreRegistry.storeRemovedForTesting = { removedID in
            guard removedID == id else { return }
            TestHostStoreRegistry.writeMarker(
                directory: self.root,
                identifier: removedID,
                date: Date(),
                processID: ProcessInfo.processInfo.processIdentifier
            )
        }
        async let firstSweep = TestHostStoreRegistry.sweepStaleStores(
            directory: root,
            isAlive: { _ in false }
        )
        async let secondSweep = TestHostStoreRegistry.sweepStaleStores(
            directory: root,
            isAlive: { _ in false }
        )
        _ = await (firstSweep, secondSweep)
        TestHostStoreRegistry.storeRemovedForTesting = nil

        XCTAssertTrue(FileManager.default.fileExists(atPath: marker(id).path))
        let kept = try XCTUnwrap(try? String(contentsOf: marker(id), encoding: .utf8))
        let keptPID = kept.split(whereSeparator: \.isNewline).last.map(String.init)
        XCTAssertEqual(keptPID, "\(ProcessInfo.processInfo.processIdentifier)")

        let fresh = WKWebsiteDataStore(forIdentifier: id)
        let after = await fresh.httpCookieStore.allCookies()
        XCTAssertFalse(after.contains { $0.value == value })
    }

    /// When WebKit refuses removal (the store is still in use), the marker stays so a
    /// later sweep does not lose track of the store.
    func testMarkerIsKeptWhenStoreRemovalFails() async throws {
        let id = UUID()
        createdStores.append(id)
        let value = "held-\(id.uuidString)"
        // Held for the whole sweep: the network-process reference keeps the store in
        // use, so every removal attempt fails (see the parity suite's helper).
        let store = WKWebsiteDataStore(forIdentifier: id)
        try await Self.seed(cookieValue: value, in: store)
        TestHostStoreRegistry.writeMarker(
            directory: root,
            identifier: id,
            date: Date(timeIntervalSinceNow: -3 * 60 * 60),
            processID: 999_999
        )

        let removed = await TestHostStoreRegistry.sweepStaleStores(
            directory: root,
            isAlive: { _ in false }
        )
        XCTAssertTrue(removed.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker(id).path))
        let after = await store.httpCookieStore.allCookies()
        XCTAssertTrue(after.contains { $0.value == value })
    }

    private func marker(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: false)
    }

    private static func seed(cookieValue value: String, in store: WKWebsiteDataStore) async throws {
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "registry.invalid",
            .path: "/",
            .name: "rain_registry",
            .value: value,
            .secure: "TRUE",
        ]))
        await store.httpCookieStore.setCookie(cookie)
    }

    private static func storeExists(_ id: UUID) async -> Bool {
        let identifiers: [UUID] = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.fetchAllDataStoreIdentifiers { identifiers in
                continuation.resume(returning: identifiers)
            }
        }
        return identifiers.contains(id)
    }

    /// `WKWebsiteDataStore.remove(forIdentifier:)` rejects a store the network process
    /// still holds. Matches the parity suite's helper.
    @MainActor
    private static func removeWhenReleased(_ id: UUID) async throws {
        var lastError: Error?
        for _ in 0..<40 {
            do {
                try await WKWebsiteDataStore.remove(forIdentifier: id)
                return
            } catch {
                lastError = error
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        if let lastError { throw lastError }
    }
}
