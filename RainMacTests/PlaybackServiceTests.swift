// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AVFoundation
import Darwin
import XCTest
import UniformTypeIdentifiers
import WebKit
@testable import RainMac

/// Playback against a clip this file generates and serves on loopback.
@MainActor
final class PlaybackServiceTests: XCTestCase {
    private var directory: URL!
    private var store: BrowserLibraryStore!
    private var model: PlaylistModel!
    private var service: PlaybackService?
    private var server: RangeMediaServer?
    private var defaults: UserDefaults?
    private var defaultsName: String?

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-playback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try await BrowserLibraryStore.open(at: directory.appendingPathComponent("library.sqlite"))
        model = PlaylistModel(store: PlaylistStore(queue: store.databaseQueue))
    }

    override func tearDown() async throws {
        service?.stop()
        service = nil
        server?.stop()
        server = nil
        if let defaults, let defaultsName {
            defaults.removePersistentDomain(forName: defaultsName)
        }
        defaults = nil
        defaultsName = nil
        model = nil
        store = nil
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testResumeRestoresTheStoredPosition() async throws {
        let file = try await ClipFixture.mp4()
        let size = fileSize(file)
        XCTAssertGreaterThan(size, 1_000)
        let server = try RangeMediaServer(body: try Data(contentsOf: file))
        self.server = server
        let page = url(server, "/watch")
        let stream = url(server, "/clip.mp4")
        let probe = PlaylistProbe(timeout: 8)
        let playable = await probe.isPlayable(stream, pageURL: page, cookieHeader: nil)
        XCTAssertTrue(playable, "probe rejected the fixture (\(size) bytes)")

        let item = try add(title: "Clip", page: page, stream: stream)
        let service = try makeService(probe: probe)
        service.play(item: item)
        let started = await waitUntil(timeout: 20) {
            service.player.currentTime().seconds >= 3
        }
        let played = service.player.currentTime().seconds
        XCTAssertTrue(
            started,
            "playback did not reach 3s, time=\(played) error=\(service.playbackError ?? "") item=\(String(describing: service.player.currentItem?.error))"
        )
        XCTAssertLessThan(played, 5)
        service.close(keepingPlayback: false)
        let closedAt = service.player.currentTime().seconds

        let stored = try XCTUnwrap(storedPosition(item.id))
        XCTAssertGreaterThanOrEqual(stored, 2.5)
        XCTAssertLessThan(stored, 5)
        XCTAssertEqual(stored, closedAt, accuracy: 0.35)

        let fresh = try XCTUnwrap(model.item(id: item.id))
        service.play(item: fresh)
        let deadline = Date().addingTimeInterval(12)
        var landed = false
        while Date() < deadline {
            if let applied = service.appliedResumeSeconds {
                XCTAssertEqual(applied, stored, accuracy: 0.05)
                if abs(service.player.currentTime().seconds - stored) < 1.2 {
                    landed = true
                    break
                }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(service.appliedResumeSeconds ?? -1, stored, accuracy: 0.05)
        XCTAssertTrue(landed, "time \(service.player.currentTime().seconds) did not land near \(stored)")
    }

    func testSameRateDoesNotReenterTheObserver() async throws {
        let file = try await ClipFixture.mp4()
        let item = try add(title: "Rate", page: URL(string: "http://127.0.0.1/watch")!, stream: file)
        let service = try makeService()

        let pausedWrites = service.rateWriteCount
        service.setSpeed(1.5)
        let afterFirst = service.rateWriteCount
        XCTAssertGreaterThan(afterFirst, pausedWrites)
        XCTAssertEqual(service.player.defaultRate, 1.5)
        service.setSpeed(1.5)
        XCTAssertEqual(service.rateWriteCount, afterFirst)

        service.play(item: item)
        let playing = await waitUntil(timeout: 15) {
            service.player.timeControlStatus == .playing
        }
        XCTAssertTrue(
            playing,
            "playback did not start status=\(service.player.timeControlStatus.rawValue) item=\(String(describing: service.player.currentItem?.status.rawValue)) error=\(String(describing: service.player.currentItem?.error))"
        )
        try await Task.sleep(nanoseconds: 200_000_000)
        service.setSpeed(1.5)
        try await Task.sleep(nanoseconds: 200_000_000)
        let writes = service.rateWriteCount
        let entries = service.timeControlEntries
        service.setSpeed(1.5)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(service.rateWriteCount, writes)
        XCTAssertLessThan(service.timeControlEntries - entries, 3)
    }

    func testExpiredStreamRedetectsOnceThenShowsUnavailable() async throws {
        let file = try await ClipFixture.mp4()
        let server = try RangeMediaServer(body: try Data(contentsOf: file))
        self.server = server
        let page = url(server, "/watch")
        let clip = url(server, "/clip.mp4")
        let redetector = CountingRedetector()
        redetector.next = .stream(clip)
        let item = try add(title: "Gone", page: page, stream: url(server, "/gone.mp4"))
        let service = try makeService(redetector: redetector)
        service.play(item: item)

        let ready = await waitUntil(timeout: 25) {
            service.player.currentItem?.status == .readyToPlay && service.current?.url == clip
        }
        XCTAssertTrue(
            ready,
            "error=\(service.playbackError ?? "") calls=\(redetector.calls) url=\(String(describing: service.current?.url))"
        )
        XCTAssertEqual(redetector.calls, 1)
        XCTAssertNil(service.playbackError)
        XCTAssertEqual(model.item(id: item.id)?.streamURL, clip)
        let asset = try XCTUnwrap(service.player.currentItem?.asset as? AVURLAsset)
        XCTAssertEqual(asset.url, clip)

        redetector.next = .stream(url(server, "/nope.mp4"))
        let before = redetector.calls
        let second = try add(title: "Again", page: page, stream: url(server, "/gone-again.mp4"))
        service.play(item: second)
        let failed = await waitUntil(timeout: 20) {
            service.playbackError == PlaybackService.unavailableMessage && service.current == nil
        }
        XCTAssertTrue(failed, "error=\(service.playbackError ?? "") calls=\(redetector.calls)")
        XCTAssertEqual(redetector.calls, before + 1)
        XCTAssertEqual(service.sourceItem?.id, second.id)
    }

    func testSleepTimerPausesAtExpiry() async throws {
        let file = try await ClipFixture.mp4()
        let item = try add(title: "Sleep", page: URL(string: "http://127.0.0.1/watch")!, stream: file)
        let clock = ManualPlaybackScheduler()
        let service = try makeService(scheduler: clock)
        service.play(item: item)
        let loaded = await waitUntil(timeout: 10) { service.current != nil }
        XCTAssertTrue(loaded, service.playbackError ?? "no current item")

        service.setSleep(.minutes(15))
        clock.advance(by: 899)
        XCTAssertEqual(service.sleep, .minutes(15))
        XCTAssertNotEqual(service.pauseOrigin, "sleep")
        clock.advance(by: 1)
        XCTAssertEqual(service.pauseOrigin, "sleep")
        XCTAssertEqual(service.sleep, .off)
        XCTAssertTrue(service.isPrimaryPaused)
        XCTAssertEqual(service.player.rate, 0)
    }

    func testRemovingTheLastPlayingItemStopsThePlayer() async throws {
        let file = try await ClipFixture.mp4()
        let item = try add(title: "Last", page: URL(string: "http://127.0.0.1/watch")!, stream: file)
        let service = try makeService()
        service.play(item: item)
        let playing = await waitUntil(timeout: 15) { service.player.rate > 0 }
        XCTAssertTrue(playing, service.playbackError ?? "did not start")
        service.deleteQueueItems([item.id])
        let stopped = await waitUntil { service.player.rate == 0 && service.player.currentItem == nil }
        XCTAssertTrue(stopped)
        XCTAssertEqual(service.player.rate, 0)
        XCTAssertNil(service.player.currentItem)
        XCTAssertNil(service.current)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(service.player.rate, 0)
        XCTAssertNil(service.player.currentItem)
    }

    /// The shared jar is Personal's cookie jar on the Mac: `WKWebsiteDataStore.default()` keeps
    /// its cookies in the same file. Rain emptied it at launch and before each asset, and
    /// every Personal cookie on disk at launch was gone after the next quit. Playback leaves the jar alone, and the
    /// inert asset cookie still keeps its cookies off the media host.
    func testSharedCookieJarIsKeptAndNeverSentToAMediaHost() async throws {
        executionTimeAllowance = 40
        let policy = HTTPCookieStorage.shared.cookieAcceptPolicy
        let file = try await ClipFixture.mp4()
        let server = try RangeMediaServer(body: try Data(contentsOf: file))
        self.server = server
        server.setResponseCookie("rain_loop=1; Path=/")
        let page = url(server, "/watch")
        let stream = url(server, "/clip.mp4")
        let art = url(server, "/art.png")
        let item = try add(title: "Cookie", page: page, stream: stream, thumbnail: art)
        let service = try makeService()
        service.play(item: item)
        let played = await waitUntil(timeout: 20) {
            service.player.rate > 0 && server.recordedRequests().contains { $0.path == "/art.png" }
        }
        XCTAssertTrue(played, "rate=\(service.player.rate) art=\(server.recordedRequests().map(\.path))")
        XCTAssertEqual(HTTPCookieStorage.shared.cookieAcceptPolicy, policy)

        service.stop()
        server.stop()
        let bare = try RangeMediaServer(body: try Data(contentsOf: file))
        self.server = bare
        let profile = try await store.createProfile(name: "Origin")
        let added = try add(
            title: "Deleted",
            page: url(bare, "/watch"),
            stream: url(bare, "/clip.mp4"),
            profileID: profile.id
        )
        try await store.deleteProfile(id: profile.id)
        model.reload()
        let deleted = try XCTUnwrap(model.item(id: added.id))
        XCTAssertNil(deleted.browserProfileID)
        let seeded = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "127.0.0.1",
            .path: "/",
            .name: "rain_shared",
            .value: "seed",
        ]))
        HTTPCookieStorage.shared.setCookie(seeded)
        defer { HTTPCookieStorage.shared.deleteCookie(seeded) }
        let planted = (HTTPCookieStorage.shared.cookies ?? []).contains { $0.name == "rain_shared" }
        XCTAssertTrue(planted)
        XCTAssertEqual(HTTPCookieStorage.shared.cookieAcceptPolicy, policy)
        service.play(item: deleted)
        let requested = await waitUntil(timeout: 20) {
            bare.recordedRequests().contains { $0.path == "/clip.mp4" }
        }
        XCTAssertTrue(requested, "no clip request \(bare.recordedRequests().map(\.path))")
        // Rain's own pictures, such as Playlist thumbnails, neither send the jar's cookies nor
        // keep their replies' cookies.
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="))
        bare.setRoute("/thumb.png", bytes: png, type: "image/png")
        bare.setResponseCookie("rain_thumb=1; Path=/", for: "/thumb.png")
        defer {
            for cookie in HTTPCookieStorage.shared.cookies ?? [] where cookie.name == "rain_thumb" {
                HTTPCookieStorage.shared.deleteCookie(cookie)
            }
        }
        let thumbnail = await RainNetwork.image(at: url(bare, "/thumb.png"))
        XCTAssertNotNil(thumbnail, "no picture from \(bare.recordedRequests().map(\.path))")
        XCTAssertFalse((HTTPCookieStorage.shared.cookies ?? []).contains { $0.name == "rain_thumb" },
                       "A picture's reply cookie entered the shared jar")
        let cookies = bare.recordedRequests().compactMap(\.cookie)
        XCTAssertTrue(cookies.isEmpty, "cookie headers \(cookies)")
        XCTAssertTrue((HTTPCookieStorage.shared.cookies ?? []).contains { $0.name == "rain_shared" },
                      "Playback emptied the shared cookie jar, which holds Personal's cookies")
        XCTAssertEqual(HTTPCookieStorage.shared.cookieAcceptPolicy, policy)
    }

    /// F4b regression: A's late native response must not authenticate B once B has started.
    func testLateNativeResponseCannotLeakCookiesAcrossPlaylistProfiles() async throws {
        try await assertLateNativeResponseIsolation(withOriginCookies: true)
    }

    func testLateNativeResponseCannotLeakAcrossProfilesWithoutOriginCookies() async throws {
        try await assertLateNativeResponseIsolation(withOriginCookies: false)
    }

    func testLateHLSResponseCannotLeakAcrossProfilesWithoutOriginCookies() async throws {
        try await assertLateNativeResponseIsolation(withOriginCookies: false, hls: true)
    }

    private func assertLateNativeResponseIsolation(withOriginCookies: Bool, hls: Bool = false) async throws {
        executionTimeAllowance = 55
        let variant = "\(hls ? "hls" : "mp4")-\(withOriginCookies ? "with-origin-cookies" : "without-origin-cookies")"
        let file = try await ClipFixture.mp4()
        let server = try RangeMediaServer(body: try Data(contentsOf: file))
        self.server = server
        let root = "/isolation-\(UUID().uuidString)"
        let aPath = root + (hls ? "/a-master.m3u8" : "/a.mp4")
        let bStartPath = root + (hls ? "/b-master.m3u8" : "/b-start.mp4")
        let bFinalPath = root + (hls ? "/b-media.m3u8" : "/b.mp4")
        var expectedBPaths = [bStartPath, bFinalPath]
        var hlsSegmentDurations: [Double] = []
        if hls {
            var fixture: HLSIsolationFixture?
            var fixtureError: Error?
            let generation = Task { @MainActor in
                do { fixture = try await HLSIsolationFixture.make(from: file) }
                catch { fixtureError = error }
            }
            defer { generation.cancel() }
            let generated = await waitUntil(timeout: 12) { fixture != nil || fixtureError != nil }
            XCTAssertTrue(generated, "HLS fixture generation timed out")
            if let fixtureError { throw fixtureError }
            let media = try XCTUnwrap(fixture, "HLS fixture was not generated")
            hlsSegmentDurations = media.segments.map(\.duration)
            for prefix in ["a", "b"] {
                let paths = media.install(on: server, root: root, prefix: prefix)
                if prefix == "b" { expectedBPaths = paths }
            }
        } else {
            server.setRoute(aPath, bytes: try Data(contentsOf: file))
            server.setRoute(bStartPath, redirect: bFinalPath)
            server.setRoute(bFinalPath, bytes: try Data(contentsOf: file))
        }
        server.setResponseCookie("leak=A; Path=\(root)/", for: aPath)
        server.holdResponse(for: aPath)
        server.holdResponse(for: bStartPath)
        func isLeak(_ cookie: HTTPCookie) -> Bool {
            cookie.domain == "localhost" && cookie.path == root + "/"
                && cookie.name == "leak" && cookie.value == "A"
        }
        func sharedJarHasLeak() -> Bool {
            (HTTPCookieStorage.shared.cookies ?? []).contains(where: isLeak)
        }
        // Sample during every bounded race wait as well as at the explicit checkpoints.
        var observedSharedLeak = false
        let raceDeadline = Date().addingTimeInterval(35)
        func raceWait(timeout: TimeInterval, _ condition: @MainActor () -> Bool) async -> Bool {
            await waitUntil(timeout: max(0, min(timeout, raceDeadline.timeIntervalSinceNow))) {
                observedSharedLeak = observedSharedLeak || sharedJarHasLeak()
                return condition()
            }
        }
        defer {
            server.releaseIsolationResponse(for: aPath)
            server.releaseIsolationResponse(for: bStartPath)
            server.stop()
            for cookie in HTTPCookieStorage.shared.cookies ?? [] where cookie.path == root + "/" {
                HTTPCookieStorage.shared.deleteCookie(cookie)
            }
        }

        let previousModel = PlaylistCenter.model
        let previousQueue = PlaylistCenter.queue
        PlaylistCenter.install(queue: store.databaseQueue)
        defer { PlaylistCenter.restoreForTesting(model: previousModel, queue: previousQueue) }
        let probe = NativeIsolationProbe()
        let service = try makeService(probe: probe)
        func diagnostic() -> String {
            let requests = server.recordedRequests().map {
                "\($0.method) \($0.path) Range=\($0.range ?? "<nil>") Cookie=\($0.cookie ?? "<nil>")"
            }.joined(separator: " | ")
            return "requests=[\(requests)] current=\(String(describing: service.current)) "
                + "playbackError=\(service.playbackError ?? "<nil>") "
                + "resolving=\(service.isResolvingStream) source=\(String(describing: service.sourceItem?.id)) "
                + "asset=\(String(describing: (service.player.currentItem?.asset as? AVURLAsset)?.url)) "
                + "itemError=\(String(describing: service.player.currentItem?.error)) probe=\(probe.requests)"
        }
        // Keep the HTTP host a DNS name, while the listener stays IPv4 loopback only.
        func mediaURL(_ path: String) -> URL {
            URL(string: "http://localhost:\(server.port)\(path)")!
        }
        let alpha = try await store.createProfile(name: "Isolation A")
        let beta = try await store.createProfile(name: "Isolation B")
        // Retain both WebKit stores across set/get and playback. A completion from
        // setCookie alone does not prove a later store instance returns the cookie.
        let originStores = [alpha.id, beta.id].map { ProfileDataStores.websiteDataStore(for: $0) }
        defer { withExtendedLifetime(originStores) {} }
        for (index, pair) in [(alpha.id, "one"), (beta.id, "two")].enumerated() {
            let (id, value) = pair
            let present = PlaylistOriginStore.profileExists(id)
            XCTAssertTrue(present, "SETUP PROFILE \(value): absent from PlaylistCenter.queue; \(diagnostic())")
            guard present else { return }
            guard withOriginCookies else { continue }
            let cookie = try XCTUnwrap(HTTPCookie(properties: [
                .domain: "localhost", .path: root + "/", .name: "origin", .value: value,
                .version: 0, .expires: Date().addingTimeInterval(3600),
                .originURL: mediaURL(root + "/"),
            ]), "SETUP COOKIE \(value): invalid cookie properties; \(diagnostic())")
            var installed = false
            originStores[index].httpCookieStore.setCookie(cookie) { installed = true }
            let seeded = await raceWait(timeout: 5) { installed }
            XCTAssertTrue(seeded, "SETUP COOKIE \(value): write callback did not finish; \(diagnostic())")
            guard seeded else { return }
            var roundTrip: [HTTPCookie]?
            let read = Task { @MainActor in
                roundTrip = await PlaylistCookieJar.cookies(for: mediaURL(aPath), profileID: id)
            }
            defer { read.cancel() }
            let readFinished = await raceWait(timeout: 5) { roundTrip != nil }
            let cookieDetails = (roundTrip ?? []).map {
                "\($0.name)=\($0.value) domain=\($0.domain) path=\($0.path) "
                    + "version=\($0.version) expires=\(String(describing: $0.expiresDate))"
            }
            let matched = readFinished && (roundTrip ?? []).contains { $0.name == "origin" && $0.value == value }
            XCTAssertTrue(matched,
                          "SETUP JAR \(value): real profile lookup/read/match failed, cookies=\(cookieDetails); \(diagnostic())")
            guard matched else { return }
        }
        let a = try add(title: "Isolation A", page: mediaURL(root + "/watch-a"),
                        stream: mediaURL(aPath), profileID: alpha.id)
        let b = try add(title: "Isolation B", page: mediaURL(root + "/watch-b"),
                        stream: mediaURL(bStartPath), profileID: beta.id)
        // The probe records the real service cookie hand-off without making requests.
        service.play(item: a)
        let aHeld = await raceWait(timeout: 10) {
            server.recordedRequests().contains { $0.path == aPath && $0.method == "GET" }
        }
        XCTAssertTrue(aHeld, "SETUP A: native GET did not reach the held response; \(diagnostic())")
        guard aHeld else { return }
        if withOriginCookies {
            let aRequests = server.recordedRequests().filter { $0.path == aPath }
            let aHasOrigin = aRequests.contains { Self.hasCookie("origin=one", in: $0.cookie) }
            XCTAssertTrue(aHasOrigin,
                          "SETUP A: native request lost origin=one after the verified jar read; \(diagnostic())")
            guard aHasOrigin else { return }
        }
        let aAsset = try XCTUnwrap(service.player.currentItem?.asset,
                                   "SETUP A: no installed asset; \(diagnostic())")
        // Ask the actual A asset to continue a public metadata load. Whether it
        // survives replacement is checked below, rather than assumed. No synthetic
        // request or shared-jar seeding stands in for the late Set-Cookie.
        var aLoadStarted = false
        var aFinished = false
        var aLoadError: Error?
        let aLoad = Task { @MainActor in
            aLoadStarted = true
            do { _ = try await aAsset.load(.duration) } catch { aLoadError = error }
            aFinished = true
        }
        defer {
            aLoad.cancel()
            aAsset.cancelLoading()
            service.stop()
        }
        let metadataStarted = await raceWait(timeout: 5) { aLoadStarted }
        XCTAssertTrue(metadataStarted, "SETUP A LOAD: metadata task did not start; \(diagnostic())")
        guard metadataStarted else { return }
        service.play(item: b)
        // start() assigns current, calls makeAsset and installs the new player
        // item synchronously. Do not require B's network GET yet: AVFoundation
        // may defer it behind A's pending load.
        let bInstalled = await raceWait(timeout: 10) {
            guard let replacement = service.player.currentItem?.asset else { return false }
            return service.current?.playlistItemID == b.id && service.current?.url == b.streamURL
                && replacement !== aAsset
        }
        XCTAssertTrue(bInstalled,
                      "SETUP B INSTALL: replacement did not pass makeAsset and install its asset; \(diagnostic())")
        guard bInstalled else { return }
        XCTAssertFalse(aFinished,
                       "SETUP ORDER: A finished before release, error=\(String(describing: aLoadError)); \(diagnostic())")
        guard !aFinished else { return }
        server.releaseIsolationResponse(for: aPath)
        let aDelivered = await raceWait(timeout: 10) { aFinished }
        let sharedJarAfterA = sharedJarHasLeak()
        XCTAssertFalse(sharedJarAfterA, "ISOLATION: A's exact response cookie entered the shared jar; \(diagnostic())")
        print("T44-DIAG variant=\(variant) shared-jar-after-A=\(sharedJarAfterA)")
        XCTAssertTrue(aDelivered, "SETUP A LATE: retained native load did not finish after release; \(diagnostic())")
        XCTAssertNil(aLoadError, "SETUP A LATE: native asset failed instead of accepting the media response; \(diagnostic())")
        guard aDelivered, aLoadError == nil else { return }
        // B's asset exists. Probe whether later native loading consults cookies
        // placed in the shared jar after it was made.
        let planted = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "localhost", .path: root + "/", .name: "planted", .value: "shared",
            .version: 0, .expires: Date().addingTimeInterval(3600),
        ]), "SETUP PLANTED: invalid cookie properties; \(diagnostic())")
        HTTPCookieStorage.shared.setCookie(planted)
        defer { HTTPCookieStorage.shared.deleteCookie(planted) }
        let bURL = mediaURL(bStartPath)
        let plantedPresent = (HTTPCookieStorage.shared.cookies(for: bURL) ?? []).contains {
            $0.domain == planted.domain && $0.path == planted.path
                && $0.name == planted.name && $0.value == planted.value
        }
        XCTAssertTrue(plantedPresent, "SETUP PLANTED: shared jar rejected the control cookie; \(diagnostic())")
        guard plantedPresent else { return }
        let bHeld = await raceWait(timeout: 10) {
            server.recordedRequests().contains { $0.path == bStartPath && $0.method == "GET" }
        }
        XCTAssertTrue(bHeld, "SETUP B GET: no held native GET after A completed; \(diagnostic())")
        guard bHeld else { return }
        server.releaseIsolationResponse(for: bStartPath)
        let bRequested = await raceWait(timeout: 10) {
            server.recordedRequests().contains { $0.path == bFinalPath && $0.method == "GET" }
        }
        XCTAssertTrue(bRequested, "SETUP B NEXT: native redirected GET was never observed; \(diagnostic())")
        guard bRequested else { return }
        let bReady = await raceWait(timeout: 10) {
            service.player.currentItem?.status == .readyToPlay && service.current?.playlistItemID == b.id
        }
        XCTAssertTrue(bReady, "SETUP B MEDIA: replacement did not become playable; \(diagnostic())")
        XCTAssertFalse(sharedJarHasLeak(), "ISOLATION: A's exact response cookie is in the shared jar after B ready; \(diagnostic())")
        guard bReady else { return }
        if hls {
            let firstSegmentDuration = try XCTUnwrap(hlsSegmentDurations.first)
            service.player.isMuted = true
            service.player.play()
            var missingPaths = expectedBPaths
            var advanced = false
            var bufferedSegment = false
            var loadedRanges: [CMTimeRange] = []
            // Give media loading its own bounded wait: setup may have consumed
            // the race deadline. Keep sampling the shared jar during this wait.
            _ = await waitUntil(timeout: 8) {
                observedSharedLeak = observedSharedLeak || sharedJarHasLeak()
                let gets = Set(server.recordedRequests().filter { $0.method == "GET" }.map(\.path))
                missingPaths = expectedBPaths.filter { !gets.contains($0) }
                let time = service.player.currentTime().seconds
                advanced = time.isFinite && time > 0
                loadedRanges = service.player.currentItem?.loadedTimeRanges.map(\.timeRangeValue) ?? []
                // The inactive, muted test host need not tick the HLS clock.
                // A loaded range covering the first actual writer segment also
                // proves media readiness; readyToPlay alone is insufficient.
                let tolerance = 1.0 / 600
                bufferedSegment = loadedRanges.contains { range in
                    let start = range.start.seconds
                    let end = CMTimeRangeGetEnd(range).seconds
                    return start.isFinite && end.isFinite && start >= -tolerance
                        && start <= tolerance && end >= firstSegmentDuration - tolerance
                }
                return missingPaths.isEmpty && (advanced || bufferedSegment)
            }
            let coverage = "segments=\(hlsSegmentDurations.count) durations=\(hlsSegmentDurations) "
                + "expectedPaths=\(expectedBPaths) missingPaths=\(missingPaths) "
                + "advanced=\(advanced) bufferedSegment=\(bufferedSegment) "
                + "time=\(service.player.currentTime().seconds) loadedRanges=\(loadedRanges) "
                + "rate=\(service.player.rate) timeControlStatus=\(service.player.timeControlStatus.rawValue) "
                + "waitingReason=\(String(describing: service.player.reasonForWaitingToPlay))"
            print("T44-DIAG HLS \(coverage)")
            XCTAssertTrue(missingPaths.isEmpty,
                          "HLS RESOURCE COVERAGE: B did not fetch every fixture resource; \(coverage); \(diagnostic())")
            XCTAssertTrue(advanced || bufferedSegment,
                          "HLS MEDIA READINESS: B neither advanced nor buffered a complete first segment; \(coverage); \(diagnostic())")
        }
        XCTAssertFalse(sharedJarHasLeak(), "ISOLATION: shared jar contains A's cookie after playback; \(diagnostic())")
        XCTAssertFalse(observedSharedLeak, "ISOLATION: observed A's cookie in the shared jar during the race")
        let bRequests = server.recordedRequests().filter { $0.path.hasPrefix(root + "/b") }
        XCTAssertTrue(bRequests.allSatisfy { !Self.hasCookie("leak=A", in: $0.cookie) },
                      "ISOLATION: profile 2's native requests carried A's late leak=A cookie; shared-jar-after-A=\(sharedJarAfterA): \(bRequests)")
        let plantedReachedB = bRequests.contains { Self.hasCookie("planted=shared", in: $0.cookie) }
        print("T44-DIAG variant=\(variant) planted-reached-B=\(plantedReachedB)")
        XCTAssertFalse(plantedReachedB,
                       "ISOLATION PLANTED: profile 2's native requests carried planted=shared from the shared jar: \(bRequests)")
        if withOriginCookies {
            let bGets = bRequests.filter { $0.method == "GET" }
            XCTAssertTrue(bGets.allSatisfy { Self.hasCookie("origin=two", in: $0.cookie) },
                          "ORIGIN B: native GETs lost profile 2's own origin cookie: \(bGets)")
        }
    }

    private static func hasCookie(_ pair: String, in header: String?) -> Bool {
        (header ?? "").split(separator: ";").contains {
            $0.trimmingCharacters(in: .whitespaces) == pair
        }
    }

    func testQueuedFailureDoesNotCancelTheNextResolution() async throws {
        executionTimeAllowance = 30
        let file = try await ClipFixture.mp4()
        let bad = directory.appendingPathComponent("bad.mp4")
        try Data("not a media file".utf8).write(to: bad)
        let gate = StatusGate()
        var entered = false
        let probe = GatedProbe()
        let redetector = CountingRedetector()
        let service = try makeService(redetector: redetector, probe: probe)
        service.beforeFailedItemCallback = {
            entered = true
            await gate.wait()
        }
        let failed = try add(title: "A", page: URL(string: "http://127.0.0.1/a")!, stream: bad)
        service.play(item: failed)
        let queued = await waitUntil(timeout: 15) { entered }
        XCTAssertTrue(queued, "item status \(service.player.currentItem?.status.rawValue ?? -1)")

        let server = try RangeMediaServer(body: try Data(contentsOf: file))
        self.server = server
        let next = try add(title: "B", page: url(server, "/watch"), stream: url(server, "/clip.mp4"))
        service.play(item: next)
        let resolving = await waitUntil { probe.calls >= 1 && service.isResolvingStream }
        XCTAssertTrue(resolving, "calls=\(probe.calls) resolving=\(service.isResolvingStream)")
        gate.release()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(redetector.calls, 0)
        XCTAssertNil(service.playbackError)
        XCTAssertEqual(probe.calls, 1)
        XCTAssertTrue(service.isResolvingStream)
        probe.finish(true)
        let started = await waitUntil(timeout: 15) { service.current?.playlistItemID == next.id }
        XCTAssertTrue(started, service.playbackError ?? "B did not start")
        XCTAssertEqual(redetector.calls, 0)
    }

    func testCloseDropsLateSuccessAndLateFailure() async throws {
        executionTimeAllowance = 30
        let file = try await ClipFixture.mp4()
        let server = try RangeMediaServer(body: try Data(contentsOf: file))
        self.server = server
        let redetector = GatedRedetector()
        let service = try makeService(redetector: redetector)
        let first = try add(title: "Late", page: url(server, "/watch"), stream: url(server, "/gone.mp4"))
        service.play(item: first)
        let waiting = await waitUntil(timeout: 15) { redetector.calls == 1 }
        XCTAssertTrue(waiting, "redetect did not start")
        var lateStarts = 0
        service.onPlaybackStarted = { lateStarts += 1 }
        service.close(keepingPlayback: false)
        redetector.outcome = .stream(url(server, "/clip.mp4"))
        redetector.finish()
        let latePlay = await waitUntil(timeout: 2) {
            service.current != nil || service.player.currentItem != nil || service.player.rate > 0
        }
        XCTAssertFalse(latePlay)
        XCTAssertEqual(lateStarts, 0)
        XCTAssertNil(service.current)
        XCTAssertNil(service.player.currentItem)
        XCTAssertEqual(service.player.rate, 0)

        let second = try add(title: "Later", page: url(server, "/watch-2"), stream: url(server, "/gone-again.mp4"))
        service.play(item: second)
        let waitingAgain = await waitUntil(timeout: 15) { redetector.calls == 2 }
        XCTAssertTrue(waitingAgain, "second redetect did not start calls=\(redetector.calls)")
        lateStarts = 0
        service.onPlaybackStarted = { lateStarts += 1 }
        service.close(keepingPlayback: false)
        redetector.outcome = .notFound
        redetector.finish()
        let reopened = await waitUntil(timeout: 2) { lateStarts > 0 }
        XCTAssertFalse(reopened)
        XCTAssertEqual(lateStarts, 0)
        XCTAssertNil(service.player.currentItem)
        XCTAssertNotEqual(service.playbackError, PlaybackService.unavailableMessage)
    }

    func testRemovingTheResolvingItemDoesNotPlayIt() async throws {
        let file = try await ClipFixture.mp4()
        let server = try RangeMediaServer(body: try Data(contentsOf: file))
        self.server = server
        let probe = GatedProbe()
        let service = try makeService(probe: probe)
        let item = try add(title: "Loading", page: url(server, "/watch"), stream: url(server, "/clip.mp4"))
        service.play(item: item)
        let resolving = await waitUntil(timeout: 10) { probe.calls >= 1 && service.isResolvingStream }
        XCTAssertTrue(resolving, "calls=\(probe.calls)")
        service.deleteQueueItems([item.id])
        probe.finish(true)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertNil(model.item(id: item.id))
        XCTAssertNil(service.current)
        XCTAssertNil(service.player.currentItem)
        XCTAssertEqual(service.player.rate, 0)
    }

    func testPauseBeforeTheFirstTickStoresThePosition() async throws {
        let file = try await ClipFixture.mp4()
        let item = try add(title: "Pause", page: URL(string: "http://127.0.0.1/watch")!, stream: file)
        let service = try makeService()
        service.play(item: item)
        let reached = await waitUntil(timeout: 15) {
            let time = service.player.currentTime().seconds
            return time >= 3 && time < 5
        }
        XCTAssertTrue(reached, "time=\(service.player.currentTime().seconds)")
        let pausedAt = service.player.currentTime().seconds
        service.player.pause()
        let stored = await waitUntil(timeout: 5) {
            guard let position = storedPosition(item.id) else { return false }
            return abs(position - pausedAt) < 0.6
        }
        let position = try XCTUnwrap(storedPosition(item.id))
        XCTAssertTrue(stored, "stored \(position) pausedAt \(pausedAt)")
        XCTAssertEqual(position, pausedAt, accuracy: 0.6)
        XCTAssertGreaterThan(position, 2.5)
        XCTAssertLessThan(position, 5)
    }

    func testQuitFlushStoresProgressWhilePlayingThenStops() async throws {
        let file = try await ClipFixture.mp4()
        let item = try add(title: "Quit", page: URL(string: "http://127.0.0.1/watch")!, stream: file)
        let service = try makeService()
        service.play(item: item)
        let playing = await waitUntil(timeout: 15) {
            service.player.rate > 0 && service.player.currentTime().seconds >= 2
        }
        XCTAssertTrue(playing, "time=\(service.player.currentTime().seconds)")
        let time = service.player.currentTime().seconds
        service.persistProgress()
        XCTAssertGreaterThan(service.player.rate, 0)
        let stored = try XCTUnwrap(storedPosition(item.id))
        XCTAssertEqual(stored, time, accuracy: 0.35)
        service.stop()
        XCTAssertEqual(service.player.rate, 0)
        XCTAssertNil(service.player.currentItem)
        XCTAssertEqual(storedPosition(item.id) ?? -1, stored, accuracy: 0.35)
    }

    func testCredentialBearingRecoveryIsRefusedAndNotStored() async throws {
        let server = try RangeMediaServer(body: Data("nope".utf8))
        self.server = server
        let redetector = CountingRedetector()
        let credential = try XCTUnwrap(URL(string: "http://user:secret@127.0.0.1:\(server.port)/clip.mp4"))
        redetector.next = .stream(credential)
        let probe = RecordingProbe()
        let item = try add(title: "Secret", page: url(server, "/watch"), stream: url(server, "/gone.mp4"))
        let service = try makeService(redetector: redetector, probe: probe)
        service.play(item: item)
        let failed = await waitUntil(timeout: 15) {
            service.playbackError == PlaybackService.unavailableMessage
        }
        XCTAssertTrue(failed, service.playbackError ?? "still resolving")
        XCTAssertEqual(redetector.calls, 1)
        XCTAssertFalse(probe.urls.contains { $0.user != nil || $0.password != nil })
        XCTAssertEqual(model.item(id: item.id)?.streamURL, url(server, "/gone.mp4"))
        let again = PlaylistModel(store: PlaylistStore(queue: store.databaseQueue))
        XCTAssertEqual(again.item(id: item.id)?.streamURL, url(server, "/gone.mp4"))
    }

    func testAddingToThePlayingFolderPlaysTheNewItemAtTheEnd() async throws {
        executionTimeAllowance = 40
        let file = try await ClipFixture.mp4()
        let first = try copyClip(file, named: "a.mp4")
        let second = try copyClip(file, named: "b.mp4")
        let third = try copyClip(file, named: "c.mp4")
        let a = try add(title: "A", page: URL(string: "http://127.0.0.1/a")!, stream: first)
        let b = try add(title: "B", page: URL(string: "http://127.0.0.1/b")!, stream: second)
        let service = try makeService()
        service.play(item: a)
        let playing = await waitUntil(timeout: 15) { service.current?.playlistItemID == a.id && service.player.rate > 0 }
        XCTAssertTrue(playing, service.playbackError ?? "A did not start")
        let c = try add(title: "C", page: URL(string: "http://127.0.0.1/c")!, stream: third)
        let queued = await waitUntil { service.queue.order == [a.id, b.id, c.id] }
        XCTAssertTrue(queued, "order \(service.queue.order)")
        let playedB = await finishCurrent(service, then: b.id)
        XCTAssertTrue(playedB, "did not advance to B")
        let playedC = await finishCurrent(service, then: c.id)
        XCTAssertTrue(playedC, "did not advance to C")
        XCTAssertEqual(service.current?.playlistItemID, c.id)
    }

    func testPauseDuringTheRestartSeekStaysPaused() async throws {
        executionTimeAllowance = 40
        let file = try await ClipFixture.mp4()
        let item = try add(title: "Restart", page: URL(string: "http://127.0.0.1/watch")!, stream: file)
        let service = try makeService()
        service.play(item: item)
        let playing = await waitUntil(timeout: 15) { service.player.rate > 0 && service.durationSeconds > 1 }
        XCTAssertTrue(playing, service.playbackError ?? "did not start")

        // Control: an undisturbed restart after the end resumes from zero.
        service.seek(toSeconds: max(0, service.durationSeconds - 0.2))
        let ended = await waitUntil(timeout: 10) { service.pauseOrigin == "ended" && service.isPrimaryPaused }
        XCTAssertTrue(ended, "item did not end")
        service.playPrimary()
        let resumed = await waitUntil(timeout: 10) { service.player.rate > 0 }
        XCTAssertTrue(resumed, "undisturbed restart did not resume")

        // A pause issued after the restart seek wins over its completion.
        service.seek(toSeconds: max(0, service.durationSeconds - 0.2))
        let endedAgain = await waitUntil(timeout: 10) { service.isPrimaryPaused }
        XCTAssertTrue(endedAgain, "item did not end again")
        service.playPrimary()
        service.pausePrimary(origin: "toggle")
        let resumedLate = await waitUntil(timeout: 2) { service.player.rate > 0 }
        XCTAssertFalse(resumedLate, "restart completion resumed over the pause")
        XCTAssertTrue(service.isPrimaryPaused)
        XCTAssertEqual(service.player.rate, 0)
    }

    func testCloseDuringTheRestartSeekStaysPaused() async throws {
        executionTimeAllowance = 40
        let file = try await ClipFixture.mp4()
        let item = try add(title: "CloseRestart", page: URL(string: "http://127.0.0.1/watch")!, stream: file)
        let service = try makeService()
        service.play(item: item)
        let playing = await waitUntil(timeout: 15) { service.player.rate > 0 && service.durationSeconds > 1 }
        XCTAssertTrue(playing, service.playbackError ?? "did not start")
        service.seek(toSeconds: max(0, service.durationSeconds - 0.2))
        let ended = await waitUntil(timeout: 10) { service.pauseOrigin == "ended" && service.isPrimaryPaused }
        XCTAssertTrue(ended, "item did not end")

        // A close issued after the restart seek wins over its completion.
        service.playPrimary()
        service.close(keepingPlayback: false)
        let resumedLate = await waitUntil(timeout: 2) { service.player.rate > 0 }
        XCTAssertFalse(resumedLate, "restart completion resumed over the close")
        XCTAssertTrue(service.isPrimaryPaused)
        XCTAssertEqual(service.pauseOrigin, "close")
        XCTAssertEqual(service.player.rate, 0)
    }

    func testAddingToTheFolderWhilePausedPlaysTheNewItemAtTheEnd() async throws {
        executionTimeAllowance = 60
        let file = try await ClipFixture.mp4()
        let first = try copyClip(file, named: "a.mp4")
        let second = try copyClip(file, named: "b.mp4")
        let third = try copyClip(file, named: "c.mp4")
        let a = try add(title: "PausedA", page: URL(string: "http://127.0.0.1/a")!, stream: first)
        let b = try add(title: "PausedB", page: URL(string: "http://127.0.0.1/b")!, stream: second)
        let service = try makeService()
        service.play(item: a)
        let playing = await waitUntil(timeout: 15) { service.current?.playlistItemID == a.id && service.player.rate > 0 }
        XCTAssertTrue(playing, service.playbackError ?? "A did not start")
        service.pausePrimary(origin: "toggle")
        let paused = await waitUntil(timeout: 5) { service.isPrimaryPaused && service.player.rate == 0 }
        XCTAssertTrue(paused, "did not pause")

        // While paused nothing else writes, so only a committed-read refresh sees C.
        let c = try add(title: "PausedC", page: URL(string: "http://127.0.0.1/c")!, stream: third)
        let queued = await waitUntil { service.queue.order == [a.id, b.id, c.id] }
        XCTAssertTrue(queued, "paused queue never saw C, order \(service.queue.order)")
        service.playPrimary()
        let playedB = await finishCurrent(service, then: b.id)
        XCTAssertTrue(playedB, "did not advance to B")
        let playedC = await finishCurrent(service, then: c.id)
        XCTAssertTrue(playedC, "did not advance to C")
        XCTAssertEqual(service.current?.playlistItemID, c.id)
    }

    private func finishCurrent(_ service: PlaybackService, then nextID: UUID) async -> Bool {
        let ready = await waitUntil(timeout: 10) { service.durationSeconds > 1 }
        guard ready else { return false }
        service.seek(toSeconds: max(0, service.durationSeconds - 0.3))
        return await waitUntil(timeout: 10) { service.current?.playlistItemID == nextID }
    }

    private func copyClip(_ file: URL, named name: String) throws -> URL {
        let destination = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: file, to: destination)
        return destination
    }

    private func makeService(
        redetector: (any PlaylistRedetecting)? = nil,
        probe: any PlaylistProbing = PlaylistProbe(timeout: 8),
        scheduler: (any PlaybackScheduling)? = nil
    ) throws -> PlaybackService {
        let name = "rain.playback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaultsName = name
        self.defaults = defaults
        let service = PlaybackService(
            playlist: model,
            redetector: redetector,
            probe: probe,
            flags: { .shipping },
            scheduler: scheduler ?? SystemPlaybackScheduler(),
            defaults: defaults
        )
        service.player.volume = 0
        service.player.automaticallyWaitsToMinimizeStalling = false
        self.service = service
        return service
    }

    private func add(
        title: String,
        page: URL,
        stream: URL,
        thumbnail: URL? = nil,
        profileID: UUID? = nil
    ) throws -> PlaylistItem {
        let library = PlaylistLibrary(store: PlaylistStore(queue: store.databaseQueue))
        let outcome = try library.add(PlaylistCandidate(
            title: title,
            pageURL: page,
            streamURL: stream,
            contentType: stream.pathExtension == "m3u8" ? "application/vnd.apple.mpegurl" : "video/mp4",
            thumbnailURL: thumbnail,
            browserProfileID: profileID
        ))
        guard case .added(let item) = outcome else {
            XCTFail("add failed: \(outcome)")
            throw PlaybackTestError.addFailed
        }
        model.reload()
        return model.item(id: item.id) ?? item
    }

    private func storedPosition(_ id: UUID) -> Double? {
        PlaylistModel(store: PlaylistStore(queue: store.databaseQueue)).item(id: id)?.lastPosition
    }

    private func url(_ server: RangeMediaServer, _ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(server.port)\(path)")!
    }

    private func fileSize(_ url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
    }

    private func waitUntil(timeout: TimeInterval = 10, _ body: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !body() {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }
}

private enum PlaybackTestError: Error {
    case addFailed
}

@MainActor
private final class CountingRedetector: PlaylistRedetecting {
    var calls = 0
    var next: PlaylistRedetectOutcome = .notFound

    func redetect(_ item: PlaylistItem) async -> PlaylistRedetectOutcome {
        calls += 1
        return next
    }

    func cancel() {}
}

@MainActor
private final class GatedRedetector: PlaylistRedetecting {
    var calls = 0
    var outcome: PlaylistRedetectOutcome = .notFound
    private var continuation: CheckedContinuation<PlaylistRedetectOutcome, Never>?

    func redetect(_ item: PlaylistItem) async -> PlaylistRedetectOutcome {
        calls += 1
        return await withCheckedContinuation { continuation = $0 }
    }

    func finish() {
        let outcome = self.outcome
        continuation?.resume(returning: outcome)
        continuation = nil
    }

    func cancel() {}
}

@MainActor
private final class StatusGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuations.append($0) }
    }

    func release() {
        released = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

private final class GatedProbe: PlaylistProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    private var continuation: CheckedContinuation<Bool, Never>?
    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    func isPlayable(_ url: URL, pageURL: URL?, cookieHeader: String?) async -> Bool {
        lock.lock()
        _calls += 1
        lock.unlock()
        return await withCheckedContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }
    }

    func finish(_ value: Bool) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }
}

private final class RecordingProbe: PlaylistProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URL] = []
    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func isPlayable(_ url: URL, pageURL: URL?, cookieHeader: String?) async -> Bool {
        lock.lock()
        recorded.append(url)
        lock.unlock()
        return false
    }
}

/// Bypasses preflight only; the real player creates and loads both native assets.
private final class NativeIsolationProbe: PlaylistProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var requests: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func isPlayable(_ url: URL, pageURL: URL?, cookieHeader: String?) async -> Bool {
        record("\(url.path) Cookie=\(cookieHeader ?? "<nil>")")
        return true
    }

    private func record(_ request: String) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(request)
    }
}

/// Remux the existing six-second H.264 clip into actual HLS fMP4 output.
/// No generated media is checked in. Delegate reports supply EXTINF durations.
private struct HLSIsolationFixture {
    let initialization: Data
    let segments: [(bytes: Data, duration: Double)]

    @MainActor
    static func make(from file: URL) async throws -> Self {
        let asset = AVURLAsset(url: file)
        defer { asset.cancelLoading() }
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let formats = try await track.load(.formatDescriptions)
        let format = try XCTUnwrap(formats.first)
        try Task.checkCancellation()
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { throw FixtureError.failed("reader rejected video") }
        reader.add(output)
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        let collector = HLSSegmentCollector()
        writer.delegate = collector
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw FixtureError.failed("writer rejected video") }
        writer.add(input)
        defer {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            withExtendedLifetime(collector) {}
        }
        guard reader.startReading(), writer.startWriting() else {
            throw FixtureError.failed("start: reader=\(String(describing: reader.error)) writer=\(String(describing: writer.error))")
        }
        writer.startSession(atSourceTime: .zero)
        let deadline = Date().addingTimeInterval(8)
        func checkDeadline() throws {
            try Task.checkCancellation()
            guard Date() < deadline else { throw FixtureError.failed("HLS writer timed out") }
        }
        while true {
            try checkDeadline()
            while !input.isReadyForMoreMediaData {
                try checkDeadline()
                guard writer.status == .writing else {
                    throw FixtureError.failed("writer: \(String(describing: writer.error))")
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard let sample = output.copyNextSampleBuffer() else { break }
            guard input.append(sample) else {
                throw FixtureError.failed("append: \(String(describing: writer.error))")
            }
        }
        guard reader.status == .completed else {
            throw FixtureError.failed("reader: \(String(describing: reader.error))")
        }
        input.markAsFinished()
        writer.finishWriting {}
        while writer.status == .writing {
            try checkDeadline()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard writer.status == .completed else {
            throw FixtureError.failed("finish: \(String(describing: writer.error))")
        }
        let result = collector.snapshot()
        guard let initialization = result.initialization, !initialization.isEmpty,
              result.segments.count >= 2,
              result.segments.allSatisfy({ !$0.bytes.isEmpty && $0.duration.isFinite && $0.duration > 0 }) else {
            throw FixtureError.failed("HLS writer must produce an init map and at least two timed media segments")
        }
        return Self(initialization: initialization, segments: result.segments)
    }

    /// The media playlist redirect and all child paths remain on the same host.
    func install(on server: RangeMediaServer, root: String, prefix: String) -> [String] {
        let base = root + "/" + prefix
        let master = base + "-master.m3u8"
        let variant = base + "-variant.m3u8"
        let media = base + "-media.m3u8"
        let map = base + "-init.mp4"
        let playlistType = "application/vnd.apple.mpegurl"
        server.setRoute(master, bytes: Data("""
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-STREAM-INF:BANDWIDTH=128000
        \(variant)

        """.utf8), type: playlistType)
        server.setRoute(variant, redirect: media)
        server.setRoute(map, bytes: initialization)
        let target = Int(ceil(segments.map(\.duration).max() ?? 2))
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:\(target)",
                     "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-MAP:URI=\"\(map)\""]
        var paths = [master, variant, media, map]
        for (index, segment) in segments.enumerated() {
            let path = base + "-segment-\(index).m4s"
            server.setRoute(path, bytes: segment.bytes)
            lines += ["#EXTINF:\(segment.duration),", path]
            paths.append(path)
        }
        lines.append("#EXT-X-ENDLIST")
        server.setRoute(media, bytes: Data((lines.joined(separator: "\n") + "\n").utf8), type: playlistType)
        return paths
    }

    private enum FixtureError: Error {
        case failed(String)
    }
}

private final class HLSSegmentCollector: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var initialization: Data?
    private var segments: [(bytes: Data, duration: Double)] = []

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data,
                     segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
        lock.lock()
        defer { lock.unlock() }
        if segmentType == .initialization {
            initialization = data
        } else if segmentType == .separable {
            let duration = segmentReport?.trackReports.first { $0.mediaType == .video }?.duration.seconds ?? .nan
            segments.append((data, duration))
        }
    }

    func snapshot() -> (initialization: Data?, segments: [(bytes: Data, duration: Double)]) {
        lock.lock()
        defer { lock.unlock() }
        return (initialization, segments)
    }
}

/// Loopback HTTP with byte ranges. Optional gated routes exercise native asset isolation.
final class RangeMediaServer: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let body: Data
    private let lock = NSLock()
    private var stopped = false
    private var recorded: [(path: String, cookie: String?, method: String, range: String?)] = []
    private struct Route {
        var bytes: Data
        var type: String
        var redirect: String?
        var cookie: String?
    }
    private var routes: [String: Route] = [:]
    private var responseGates: [String: IsolationResponseGate] = [:]

    func setRoute(_ path: String, bytes: Data = Data(), type: String = "video/mp4", redirect: String? = nil) {
        lock.lock()
        routes[path] = Route(bytes: bytes, type: type, redirect: redirect)
        lock.unlock()
    }

    func setResponseCookie(_ value: String, for path: String) {
        lock.lock()
        routes[path]?.cookie = value
        lock.unlock()
    }

    func holdResponse(for path: String) {
        lock.lock()
        responseGates[path] = IsolationResponseGate()
        lock.unlock()
    }

    func releaseIsolationResponse(for path: String) {
        lock.lock()
        let gate = responseGates[path]
        lock.unlock()
        gate?.release()
    }

    /// Sent on every response, including artwork. Nil leaves the cookie header off.
    private var setCookie: String?

    func setResponseCookie(_ value: String?) {
        lock.lock()
        setCookie = value
        lock.unlock()
    }

    init(body: Data, bindHost: String = "127.0.0.1") throws {
        self.body = body
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr(bindHost))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 32) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EPERM)
        }
        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            close(fd)
            throw POSIXError(.EIO)
        }
        self.fd = fd
        port = UInt16(bigEndian: boundAddress.sin_port)
        Thread { [weak self] in self?.serve() }.start()
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        let gates = Array(responseGates.values)
        lock.unlock()
        gates.forEach { $0.release() }
        if already { return }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    func recordedRequests() -> [(path: String, cookie: String?, method: String, range: String?)] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    private func serve() {
        while !isStopped() {
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            Thread { [weak self] in self?.handle(client) }.start()
        }
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func handle(_ client: Int32) {
        var yes: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        defer { close(client) }
        guard let request = readHeader(client) else { return }
        let method = Self.method(of: request)
        let path = Self.path(of: request)
        let requestCookie = Self.headerValue("Cookie", in: request)
        lock.lock()
        recorded.append((path, requestCookie, method, Self.headerValue("Range", in: request)))
        let route = routes[path]
        let gate = responseGates[path]
        let setCookie = route?.cookie ?? self.setCookie
        lock.unlock()
        if let gate, !gate.wait(timeout: 35) { return }
        if isStopped() { return }
        if let redirect = route?.redirect {
            Self.writeString(client, Self.status("302 Found", extra: "Location: \(redirect)", cookie: setCookie))
            return
        }
        if path == "/art.png" {
            let bytes = Data("art".utf8)
            Self.writeString(
                client,
                Self.header(status: "200 OK", length: bytes.count, range: nil, type: "image/png", cookie: setCookie)
            )
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                Self.writeAll(client, base, bytes.count)
            }
            return
        }
        guard path == "/clip.mp4" || route != nil else {
            Self.writeString(client, Self.status("404 Not Found", cookie: setCookie))
            return
        }
        let body = route?.bytes ?? self.body
        let type = route?.type ?? "video/mp4"
        let total = body.count
        if method == "HEAD" {
            Self.writeString(client, Self.header(status: "200 OK", length: total, range: nil, type: type, cookie: setCookie))
            return
        }
        guard method == "GET" else {
            Self.writeString(client, Self.status("405 Method Not Allowed", cookie: setCookie))
            return
        }
        let range = Self.headerValue("Range", in: request)
        switch Self.bounds(range, total: total) {
        case .full:
            Self.writeString(client, Self.header(status: "200 OK", length: total, range: nil, type: type, cookie: setCookie))
            body.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                Self.writeAll(client, base, total)
            }
        case .slice(let start, let end):
            let length = end - start + 1
            let header = Self.header(
                status: "206 Partial Content",
                length: length,
                range: "bytes \(start)-\(end)/\(total)",
                type: type,
                cookie: setCookie
            )
            Self.writeString(client, header)
            body.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                Self.writeAll(client, base.advanced(by: start), length)
            }
        case .unsatisfiable:
            Self.writeString(
                client,
                Self.status("416 Range Not Satisfiable", extra: "Content-Range: bytes */\(total)", cookie: setCookie)
            )
        }
    }

    private func readHeader(_ client: Int32) -> String? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 2048)
        while data.count < 16_384 {
            let count = read(client, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            data.append(buffer, count: count)
            if data.range(of: Data([13, 10, 13, 10])) != nil { break }
        }
        guard !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func header(
        status: String,
        length: Int,
        range: String?,
        type: String = "video/mp4",
        cookie: String? = nil
    ) -> String {
        var lines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(type)",
            "Content-Length: \(length)",
            "Accept-Ranges: bytes",
            "Connection: close",
        ]
        if let range {
            lines.append("Content-Range: \(range)")
        }
        if let cookie {
            lines.append("Set-Cookie: \(cookie)")
        }
        return lines.joined(separator: "\r\n") + "\r\n\r\n"
    }

    private static func status(_ status: String, extra: String? = nil, cookie: String? = nil) -> String {
        var lines = [
            "HTTP/1.1 \(status)",
            "Content-Length: 0",
            "Connection: close",
        ]
        if let extra {
            lines.append(extra)
        }
        if let cookie {
            lines.append("Set-Cookie: \(cookie)")
        }
        return lines.joined(separator: "\r\n") + "\r\n\r\n"
    }

    private enum Bounds {
        case full
        case slice(Int, Int)
        case unsatisfiable
    }

    private static func bounds(_ header: String?, total: Int) -> Bounds {
        guard let header else { return .full }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return .unsatisfiable }
        let spec = trimmed.dropFirst("bytes=".count).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, total > 0 else { return .unsatisfiable }
        let startText = String(parts[0])
        let endText = String(parts[1])
        if startText.isEmpty {
            guard let suffix = Int(endText), suffix > 0 else { return .unsatisfiable }
            let length = min(suffix, total)
            return .slice(total - length, total - 1)
        }
        guard let start = Int(startText), start >= 0 else { return .unsatisfiable }
        if start >= total { return .unsatisfiable }
        let end: Int
        if endText.isEmpty {
            end = total - 1
        } else if let parsed = Int(endText), parsed >= start {
            end = min(parsed, total - 1)
        } else {
            return .unsatisfiable
        }
        return .slice(start, end)
    }

    private static func method(of request: String) -> String {
        let line = request.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.split(separator: " ").first.map(String.init) ?? ""
    }

    private static func path(of request: String) -> String {
        let line = request.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return "/" }
        var raw = String(parts[1])
        if let url = URL(string: raw), url.host != nil {
            raw = url.path
        }
        let path = raw.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        return path.isEmpty ? "/" : path
    }

    private static func headerValue(_ name: String, in request: String) -> String? {
        let prefix = name.lowercased() + ":"
        for line in request.split(whereSeparator: \.isNewline).dropFirst() {
            let text = String(line)
            guard text.lowercased().hasPrefix(prefix) else { continue }
            return text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static func writeString(_ client: Int32, _ text: String) {
        let data = Data(text.utf8)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            writeAll(client, base, raw.count)
        }
    }

    @discardableResult
    private static func writeAll(_ client: Int32, _ base: UnsafeRawPointer, _ count: Int) -> Bool {
        var sent = 0
        while sent < count {
            let wrote = write(client, base.advanced(by: sent), count - sent)
            if wrote > 0 {
                sent += wrote
                continue
            }
            if wrote < 0 && errno == EINTR { continue }
            return false
        }
        return true
    }
}

/// Gates fixture responses without blocking the main actor; stop also releases them.
private final class IsolationResponseGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var released = false

    func wait(timeout: TimeInterval) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while !released {
            if !condition.wait(until: deadline) { return released }
        }
        return true
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}
