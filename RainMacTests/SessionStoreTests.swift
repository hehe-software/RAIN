// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

/// `cancelPending` has no production caller, so the quit bridge cannot reach it.
/// The same test also publishes through the debounce and retries a failed disk write:
/// those store lines run before the bridge's pipeline flush.
final class SessionStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        try super.tearDownWithError()
    }

    func testCancelPendingDropsTheDebouncedWrite() async throws {
        let url = root.appendingPathComponent("session.json")
        let debounce: UInt64 = 80_000_000
        let store = SessionStore(fileURL: url, debounceNanoseconds: debounce)
        let first = try makeSnapshot(host: "debounce.example.invalid")
        try await store.schedule(first)
        try await Task.sleep(nanoseconds: debounce + 40_000_000)
        let published = try await store.load()
        XCTAssertEqual(published, first)
        try assertPublishedMode(url)

        try await store.schedule(makeSnapshot(host: "drop.example.invalid"))
        await store.cancelPending()
        try await Task.sleep(nanoseconds: debounce + 40_000_000)
        try await store.flush()
        let kept = try await store.load()
        XCTAssertEqual(kept, first)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".rain-session-") })

        let blocker = root.appendingPathComponent("not-a-directory")
        try Data([0x1]).write(to: blocker)
        let blockedURL = blocker.appendingPathComponent("session.json")
        let blocked = SessionStore(fileURL: blockedURL, debounceNanoseconds: 60_000_000_000)
        let stale = try makeSnapshot(host: "stale.example.invalid")
        try await blocked.schedule(stale)
        do {
            try await blocked.flush()
            XCTFail("expected write failure")
        } catch is SessionStoreError {
        }
        let failure = await blocked.lastWriteFailure
        XCTAssertNotNil(failure)
        try FileManager.default.removeItem(at: blocker)
        let newest = try makeSnapshot(host: "latest.example.invalid")
        try await blocked.schedule(newest)
        try await blocked.flush()
        let loaded = try await blocked.load()
        XCTAssertEqual(loaded, newest)
        let cleared = await blocked.lastWriteFailure
        XCTAssertNil(cleared)
        try assertPublishedMode(blockedURL)
    }

    private func assertPublishedMode(_ url: URL) throws {
        let fm = FileManager.default
        let fileMode = try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(fileMode?.uint16Value, 0o600)
        let directory = url.deletingLastPathComponent()
        let dirMode = try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(dirMode?.uint16Value, 0o700)
    }

    private func makeSnapshot(host: String) throws -> SessionSnapshot {
        let tabID = UUID()
        let tab = try SessionTab(id: tabID, url: URL(string: "https://\(host)/")!)
        let group = try SessionGroup(id: UUID(), tabs: [tab], selectedTabID: tabID)
        return try SessionSnapshot(groups: [group])
    }
}
