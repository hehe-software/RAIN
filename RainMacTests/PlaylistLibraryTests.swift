// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

@MainActor
final class PlaylistLibraryTests: XCTestCase {
    private var directory: URL!
    private var store: BrowserLibraryStore!
    private var library: PlaylistLibrary!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-playlist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try await BrowserLibraryStore.open(at: directory.appendingPathComponent("library.sqlite"))
        library = PlaylistLibrary(store: PlaylistStore(queue: store.databaseQueue))
    }

    override func tearDown() async throws {
        store = nil
        library = nil
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testLiveMediaIsRejectedWithNoRow() throws {
        let outcome = try library.add(candidate(
            page: "http://127.0.0.1/live",
            stream: "http://127.0.0.1/live.m3u8",
            live: true
        ))
        XCTAssertEqual(outcome, .rejectedLive)
        XCTAssertTrue(try library.allItems().isEmpty)
    }

    func testResumePositionIsPersisted() throws {
        let item = try added(library.add(candidate(
            page: "http://127.0.0.1/resume",
            stream: "http://127.0.0.1/resume.mp4"
        )))
        let played = Date(timeIntervalSince1970: 1_700_000_000)
        try library.updatePosition(id: item.id, seconds: 12.5, playedAt: played)
        let stored = try XCTUnwrap(library.item(id: item.id))
        XCTAssertEqual(stored.lastPosition, 12.5, accuracy: 0.001)
        XCTAssertEqual(stored.lastPlayed?.timeIntervalSince1970 ?? -1, played.timeIntervalSince1970, accuracy: 0.001)
    }

    func testCredentialBearingAddIsRefusedAndNotStored() async throws {
        let probe = CountingProbe()
        let model = PlaylistModel(
            store: PlaylistStore(queue: store.databaseQueue),
            probe: probe,
            flags: { .shipping }
        )
        let credential = try XCTUnwrap(URL(string: "http://user:secret@127.0.0.1/private.mp4"))
        let media = DetectedMedia(
            name: "Secret",
            src: credential,
            pageSrc: URL(string: "http://127.0.0.1/watch")!,
            pageTitle: "Watch"
        )
        let result = await model.add(media)
        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(probe.calls, 0)
        XCTAssertTrue(try library.allItems().isEmpty)
        XCTAssertFalse(PlaylistURLRule.accepts(credential))
        XCTAssertFalse(PlaylistURLRule.accepts(URL(string: "http://user@127.0.0.1/a.mp4")!))
        XCTAssertFalse(PlaylistURLRule.accepts(URL(string: "/clip.mp4")!))
        XCTAssertFalse(PlaylistURLRule.accepts(URL(string: "file:///tmp/a.mp4")!))
        XCTAssertTrue(PlaylistURLRule.accepts(URL(string: "https://127.0.0.1/clip.mp4")!))
        let prefix = "https://127.0.0.1/"
        let room = PlaylistURLRule.maxUTF8Bytes - prefix.utf8.count
        let fitting = try XCTUnwrap(URL(string: prefix + String(repeating: "a", count: room)))
        let oversized = try XCTUnwrap(URL(string: prefix + String(repeating: "a", count: room + 1)))
        XCTAssertTrue(PlaylistURLRule.accepts(fitting))
        XCTAssertFalse(PlaylistURLRule.accepts(oversized))
    }

    func testBlobStreamsAreNotPlayable() async {
        let probe = PlaylistProbe(timeout: 1)
        let blob = URL(string: "blob:http://127.0.0.1/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let playable = await probe.isPlayable(blob, pageURL: URL(string: "http://127.0.0.1/watch"), cookieHeader: nil)
        XCTAssertFalse(playable)
    }

    func testPlaylistFlagsResolveForThisAppIdentity() {
        let document = RainConfigDocument(
            resources: RainConfigDocument.ResourcesConfig(enabled: false),
            playlist: PlaylistSettings(enabled: true, cacheFirst: true, resolvePageOnly: false, clearCache: false),
            builds: [
                "1.1.4": PlaylistBuildOverride(enabled: false),
                "1.1.4 (10)": PlaylistBuildOverride(cacheFirst: true),
                "1.0": PlaylistBuildOverride(resolvePageOnly: true),
                "1.0 (1)": PlaylistBuildOverride(clearCache: true),
            ]
        )
        let flags = RainConfiguration.playlistFlags(in: document, version: "1.0", build: "1")
        XCTAssertTrue(flags.enabled)
        XCTAssertTrue(flags.resolvePageOnly)
        XCTAssertTrue(flags.clearCache)
        XCTAssertFalse(flags.cacheFirst)

        let untouched = RainConfiguration.playlistFlags(
            in: RainConfigDocument(resources: RainConfigDocument.ResourcesConfig(enabled: true)),
            version: "9.9.9",
            build: "1"
        )
        XCTAssertEqual(untouched, .shipping)
    }

    func testDisablingPlaylistDuringProbePreventsInsertion() async throws {
        let box = FlagBox()
        let model = PlaylistModel(
            store: PlaylistStore(queue: store.databaseQueue),
            probe: FlippingProbe(box: box),
            flags: { box.settings }
        )
        let direct = DetectedMedia(
            name: "Direct",
            src: URL(string: "http://127.0.0.1/clip.mp4"),
            pageSrc: URL(string: "http://127.0.0.1/watch")!,
            pageTitle: "Watch"
        )
        let result = await model.add(direct, browserProfileID: BrowserProfile.personalID)
        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(model.totalCount, 0)
        XCTAssertTrue(try library.allItems().isEmpty)
    }

    func testAcceptedConfigRefreshesPlaylistFlags() async throws {
        let previousRoot = BrowserFilterStorage.rootOverride
        let previousModel = PlaylistCenter.model
        let previousQueue = PlaylistCenter.queue
        let root = directory.appendingPathComponent("config-root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        BrowserFilterStorage.rootOverride = root.appendingPathComponent("Browser", isDirectory: true)
        defer {
            BrowserFilterStorage.rootOverride = previousRoot
            PlaylistCenter.restoreForTesting(model: previousModel, queue: previousQueue)
        }
        PlaylistCenter.install(queue: store.databaseQueue)
        XCTAssertTrue(PlaylistCenter.model?.isEnabled == true)
        let document = RainConfigDocument(
            playlist: PlaylistSettings(enabled: false, cacheFirst: false, resolvePageOnly: false, clearCache: false)
        )
        try await RainConfiguration.accept(document)
        XCTAssertFalse(PlaylistCenter.model?.isEnabled == true)
    }

    private func candidate(
        page: String,
        stream: String? = nil,
        title: String = "Clip",
        live: Bool = false,
        profile: UUID? = nil
    ) -> PlaylistCandidate {
        PlaylistCandidate(
            title: title,
            pageURL: URL(string: page),
            streamURL: stream.flatMap(URL.init(string:)),
            isLive: live,
            browserProfileID: profile
        )
    }

    private func added(
        _ outcome: PlaylistAddOutcome,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> PlaylistItem {
        guard case .added(let item) = outcome else {
            XCTFail("expected added, got \(outcome)", file: file, line: line)
            throw PlaylistLibraryError.itemNotFound(UUID())
        }
        return item
    }
}

private final class CountingProbe: PlaylistProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded = 0
    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func isPlayable(_ url: URL, pageURL: URL?, cookieHeader: String?) async -> Bool {
        lock.lock()
        recorded += 1
        lock.unlock()
        return false
    }
}

private final class FlagBox: @unchecked Sendable {
    var enabled = true
    var settings: PlaylistSettings {
        PlaylistSettings(enabled: enabled, cacheFirst: false, resolvePageOnly: false, clearCache: false)
    }
}

private struct FlippingProbe: PlaylistProbing {
    let box: FlagBox

    func isPlayable(_ url: URL, pageURL: URL?, cookieHeader: String?) async -> Bool {
        await MainActor.run { box.enabled = false }
        return true
    }
}
