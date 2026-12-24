// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit
import XCTest
@testable import RainMac

@MainActor
final class PlaylistRedetectorTests: XCTestCase {
    private var savedShields: (any SiteShieldSettingsStore)!

    override func setUp() async throws {
        savedShields = SiteShields.store
        SiteShields.install(MemorySiteShieldSettingsStore())
        var on = SiteShieldSettings.defaults(for: "127.0.0.1")
        on.shieldsEnabled = true
        SiteShields.setShields(on, forHost: "127.0.0.1", context: nil)
    }

    override func tearDown() async throws {
        SiteShields.install(savedShields)
        // The test body released its detector and rule lists before this runs.
        PlaylistTestRules.removeCompiledRoots()
    }

    func testSameDirectoryCommitsImmediatelyAndAnotherDirectoryWaits() {
        let page = URL(string: "http://127.0.0.1/watch")!
        let item = item(
            page: page,
            stream: URL(string: "http://127.0.0.1/media/old.mp4")!
        )
        let fresh = DetectedMedia(
            name: "Clip",
            src: URL(string: "http://127.0.0.1/media/new.mp4"),
            pageSrc: page,
            pageTitle: "Clip",
            duration: 12
        )
        XCTAssertEqual(PlaylistRedetectMatching.immediateStreamURL(for: item, among: [fresh]), fresh.src)
        XCTAssertGreaterThanOrEqual(
            PlaylistRedetectMatching.shapeScore(candidate: fresh.src!, stored: item.streamURL),
            5
        )

        let elsewhere = DetectedMedia(
            name: "Clip",
            src: URL(string: "http://127.0.0.1/other/new.mp4"),
            pageSrc: page,
            pageTitle: "Clip",
            duration: 12
        )
        XCTAssertNil(PlaylistRedetectMatching.immediateStreamURL(for: item, among: [elsewhere]))
        XCTAssertEqual(PlaylistRedetectMatching.streamURL(for: item, among: [elsewhere]), elsewhere.src)

        var live = fresh
        live.isLive = true
        live.src = URL(string: "http://127.0.0.1/media/live.mp4")
        XCTAssertNil(PlaylistRedetectMatching.immediateStreamURL(for: item, among: [live]))
    }

    func testHiddenHostResolvesAnExpiredStreamAndTearsDown() async throws {
        executionTimeAllowance = 40
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/watch"))
        let fresh = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/media/new.mp4"))
        server.setRoutes([
            "/watch": """
            <!doctype html><html><head><title>Clip</title></head><body>
            <video src="\(fresh.absoluteString)" title="Clip"></video>
            </body></html>
            """,
        ])
        let profile = UUID()
        let spy = StoreSpy()
        let rule = try await PlaylistTestRules.compile(blocking: "never-hit\\.js", identifier: "rain.playlist.redetect")
        let detector = PlaylistRedetector(
            matchTimeout: 4,
            giveUpTimeout: 8,
            storeForItem: { item in spy.make(item) },
            rulesLoader: { _ in [rule] }
        )
        defer { detector.cancel() }

        let outcome = await detector.redetect(item(
            page: page,
            stream: URL(string: "http://127.0.0.1:\(server.port)/media/old.mp4")!,
            profile: profile
        ))
        XCTAssertEqual(outcome, .stream(fresh))
        XCTAssertEqual(spy.requested, profile)
        XCTAssertFalse(detector.isHosting)
        XCTAssertTrue(detector.lastCustomUserAgent == nil || detector.lastCustomUserAgent?.isEmpty == true)
        XCTAssertTrue(SiteShields.resolved(for: page, context: nil).shieldsEnabled)
    }

    func testNullOrDeletedOriginUsesAnUnauthenticatedStore() async throws {
        let page = URL(string: "http://127.0.0.1/watch")!
        let stream = URL(string: "http://127.0.0.1/media/old.mp4")!
        let previousModel = PlaylistCenter.model
        let previousQueue = PlaylistCenter.queue
        PlaylistCenter.resetForTesting()
        defer { PlaylistCenter.restoreForTesting(model: previousModel, queue: previousQueue) }

        let personal = PlaylistOriginStore.dataStore(for: item(page: page, stream: stream, profile: BrowserProfile.personalID))
        XCTAssertFalse(personal.isPersistent)
        XCTAssertFalse(personal === ProfileDataStores.websiteDataStore(for: BrowserProfile.personalID))

        let missingID = UUID()
        var asked: UUID?
        let missing = PlaylistOriginStore.dataStore(
            for: item(page: page, stream: stream, profile: missingID),
            profileExists: { $0 == BrowserProfile.personalID },
            persistentStore: { id in
                asked = id
                return .nonPersistent()
            }
        )
        XCTAssertNil(asked)
        XCTAssertFalse(missing.isPersistent)
        XCTAssertFalse(missing === ProfileDataStores.websiteDataStore(for: BrowserProfile.personalID))

        let cleared = PlaylistOriginStore.dataStore(
            for: item(page: page, stream: stream, profile: nil),
            profileExists: { _ in true },
            persistentStore: { _ in ProfileDataStores.websiteDataStore(for: BrowserProfile.personalID) }
        )
        XCTAssertFalse(cleared.isPersistent)
        XCTAssertFalse(cleared === ProfileDataStores.websiteDataStore(for: BrowserProfile.personalID))

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-playlist-origin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let libraryStore = try await BrowserLibraryStore.open(at: directory.appendingPathComponent("library.sqlite"))
        PlaylistCenter.install(queue: libraryStore.databaseQueue)
        let created = try await libraryStore.createProfile(name: "Work")
        let known = PlaylistOriginStore.dataStore(
            for: item(page: page, stream: stream, profile: created.id),
            persistentStore: { id in
                asked = id
                return .nonPersistent()
            }
        )
        XCTAssertEqual(asked, created.id)
        XCTAssertFalse(known.isPersistent)
        try await libraryStore.deleteProfile(id: created.id)
        asked = nil
        let deleted = PlaylistOriginStore.dataStore(
            for: item(page: page, stream: stream, profile: created.id),
            persistentStore: { id in
                asked = id
                return ProfileDataStores.websiteDataStore(for: BrowserProfile.personalID)
            }
        )
        XCTAssertNil(asked)
        XCTAssertFalse(deleted.isPersistent)
        XCTAssertFalse(deleted === ProfileDataStores.websiteDataStore(for: BrowserProfile.personalID))
    }

    func testHiddenHostFailsClosedWhenRulesAreUnavailable() async throws {
        executionTimeAllowance = 20
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/watch"))
        server.setRoutes(["/watch": "<!doctype html><title>Clip</title><video src=\"/media/new.mp4\"></video>"])
        let detector = PlaylistRedetector(
            matchTimeout: 2,
            giveUpTimeout: 3,
            rulesLoader: { _ in throw RulesUnavailable() }
        )
        defer { detector.cancel() }
        let outcome = await detector.redetect(item(page: page, stream: URL(string: "http://127.0.0.1/old.mp4")!))
        XCTAssertEqual(outcome, .notFound)
        XCTAssertFalse(detector.isHosting)
        XCTAssertTrue(server.recordedHits().isEmpty)
    }

    func testRecoveryDoesNotFetchABlockedResource() async throws {
        executionTimeAllowance = 40
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/watch"))
        let fresh = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/media/new.mp4"))
        server.setRoutes([
            "/watch": """
            <!doctype html><html><head><title>Clip</title></head><body>
            <script src="http://127.0.0.1:\(server.port)/blocked.js"></script>
            <video src="\(fresh.absoluteString)" title="Clip"></video>
            </body></html>
            """,
            "/blocked.js": "window.blocked = true;",
        ])
        let rule = try await PlaylistTestRules.compile(blocking: "blocked\\.js", identifier: "rain.playlist.block")
        let detector = PlaylistRedetector(
            matchTimeout: 4,
            giveUpTimeout: 8,
            rulesLoader: { _ in [rule] }
        )
        defer { detector.cancel() }
        _ = await detector.redetect(item(
            page: page,
            stream: URL(string: "http://127.0.0.1:\(server.port)/media/old.mp4")!
        ))
        XCTAssertTrue(server.recordedHits().contains { $0.path == "/watch" })
        XCTAssertFalse(server.recordedHits().contains { $0.path == "/blocked.js" })
        XCTAssertFalse(detector.isHosting)
    }

    func testRecoveryReappliesShieldsAfterRedirect() async throws {
        executionTimeAllowance = 40
        let server = try PlaylistFixtureServer(bindHost: "0.0.0.0")
        defer { server.stop() }
        var localhost = SiteShieldSettings.defaults(for: "localhost")
        localhost.shieldsEnabled = false
        SiteShields.setShields(localhost, forHost: "localhost", context: nil)
        var local = SiteShieldSettings.defaults(for: "127.0.0.1")
        local.shieldsEnabled = true
        SiteShields.setShields(local, forHost: "127.0.0.1", context: nil)
        let start = try XCTUnwrap(URL(string: "http://localhost:\(server.port)/start"))
        let land = "http://127.0.0.1:\(server.port)/land"
        server.setRoutes([
            "/start": """
            <!doctype html><html><head><title>Start</title></head><body>
            <script src="http://localhost:\(server.port)/blocked-source.js"></script>
            <script>location.replace("\(land)");</script>
            </body></html>
            """,
            "/land": """
            <!doctype html><html><head><title>Land</title></head><body>
            <script src="http://127.0.0.1:\(server.port)/blocked-land.js"></script>
            <video src="http://127.0.0.1:\(server.port)/media/land.mp4" title="Land"></video>
            </body></html>
            """,
            "/blocked-source.js": "window.source = true;",
            "/blocked-land.js": "window.land = true;",
        ])
        let rule = try await PlaylistTestRules.compile(blocking: "blocked-", identifier: "rain.playlist.redirect")
        let detector = PlaylistRedetector(
            matchTimeout: 3,
            giveUpTimeout: 8,
            rulesLoader: { _ in [rule] }
        )
        defer { detector.cancel() }
        _ = await detector.redetect(item(page: start, stream: URL(string: "http://127.0.0.1/old.mp4")!))
        let hits = server.recordedHits()
        XCTAssertTrue(hits.contains { $0.path == "/blocked-source.js" })
        XCTAssertTrue(hits.contains { $0.path == "/land" })
        XCTAssertFalse(hits.contains { $0.path == "/blocked-land.js" })
    }

    private func item(page: URL, stream: URL, profile: UUID? = nil) -> PlaylistItem {
        PlaylistItem(
            id: UUID(),
            title: "Clip",
            subtitle: "127.0.0.1",
            pageURL: page,
            streamURL: stream,
            streamKind: .file,
            thumbnailURL: nil,
            duration: 12,
            dateAdded: Date(),
            order: 0,
            folderID: PlaylistFolder.defaultID,
            lastPosition: 0,
            lastPlayed: nil,
            storageState: .none,
            storageBookmark: nil,
            storageBytes: 0,
            browserProfileID: profile
        )
    }
}

private final class StoreSpy: @unchecked Sendable {
    var requested: UUID?
    func make(_ item: PlaylistItem) -> WKWebsiteDataStore {
        requested = item.browserProfileID
        return .nonPersistent()
    }
}

private struct RulesUnavailable: Error {}
