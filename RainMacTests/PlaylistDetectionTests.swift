// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class PlaylistDetectionTests: XCTestCase {
    private var directory: URL!
    private var store: BrowserLibraryStore!
    private var sessions: [BrowserSession] = []
    private var windows: [NSWindow] = []
    private var savedFlags: (() -> PlaylistSettings)!
    private var savedSessionProvider: (() -> BrowserSession?)!
    private var savedShields: (any SiteShieldSettingsStore)!
    private var savedTabbing = false

    override func setUp() async throws {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        savedFlags = PlaylistMenu.flags
        savedSessionProvider = PlaylistMenu.sessionProvider
        PlaylistMenu.flags = { .shipping }
        savedShields = SiteShields.store
        SiteShields.install(MemorySiteShieldSettingsStore())
        var off = SiteShieldSettings.defaults(for: "127.0.0.1")
        off.shieldsEnabled = false
        SiteShields.setShields(off, forHost: "127.0.0.1", context: nil)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rain-playlist-detect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try await BrowserLibraryStore.open(at: directory.appendingPathComponent("library.sqlite"))
    }

    override func tearDown() async throws {
        PlaylistMenu.flags = savedFlags
        PlaylistMenu.sessionProvider = savedSessionProvider
        for window in windows {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        windows = []
        for session in sessions {
            session.close()
        }
        sessions = []
        SiteShields.install(savedShields)
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        store = nil
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        // Sessions above held the compiled lists; the roots go last.
        PlaylistTestRules.removeCompiledRoots()
    }

    func testFixtureDetectsLightAndShadowMediaAndNavigationClearsIt() async throws {
        executionTimeAllowance = 60
        let main = try PlaylistFixtureServer()
        let frame = try PlaylistFixtureServer()
        defer {
            main.stop()
            frame.stop()
        }
        let page = "http://127.0.0.1:\(main.port)/page"
        let empty = try XCTUnwrap(URL(string: "http://127.0.0.1:\(main.port)/empty"))
        main.setRoutes([
            "/page": Self.pageHTML(mainPort: main.port, framePort: frame.port),
            "/empty": "<!doctype html><title>Empty</title>",
        ])
        frame.setRoutes([
            "/frame": Self.frameHTML(mainPort: main.port, framePort: frame.port),
        ])

        let session = try await open(URL(string: page)!)
        let runtime = try XCTUnwrap(session.runtime)
        let detected = await waitUntil {
            self.has(session, path: "/media/light.mp4", port: main.port)
                && self.has(session, path: "/media/shadow.mp4", port: main.port)
                && self.has(session, path: "/media/frame.mp4", port: frame.port)
                && !self.containsForgery(session)
        }
        XCTAssertTrue(
            detected,
            "media=\(session.detectedMedia.map { $0.src?.absoluteString ?? $0.pageSrc.absoluteString })"
        )
        XCTAssertFalse(containsForgery(session))

        let model = libraryModel(probe: AcceptingProbe())
        session.playlistModel = model
        let first = await session.addDetectedMediaToPlaylist()
        guard case .added(let item) = first else {
            return XCTFail("expected one add, got \(first)")
        }
        XCTAssertEqual(item.folderID, PlaylistFolder.defaultID)
        XCTAssertEqual(item.browserProfileID, BrowserProfile.personalID)
        let path = item.streamURL?.path
        XCTAssertTrue(path == "/media/light.mp4" || path == "/media/shadow.mp4")
        XCTAssertEqual(item.streamURL?.port, Int(main.port))
        let second = await session.addDetectedMediaToPlaylist()
        guard case .duplicate(let duplicate) = second else {
            return XCTFail("expected dedupe, got \(second)")
        }
        XCTAssertEqual(duplicate.id, item.id)
        XCTAssertEqual(model.totalCount, 1)
        XCTAssertEqual(try PlaylistLibrary(store: PlaylistStore(queue: store.databaseQueue)).allItems().count, 1)

        runtime.webView.load(URLRequest(url: empty))
        let cleared = await waitUntil {
            !runtime.webView.isLoading
                && runtime.webView.url?.path == "/empty"
                && session.detectedMedia.isEmpty
        }
        XCTAssertTrue(cleared, "navigation left \(session.detectedMedia.count) reports")
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(session.detectedMedia.isEmpty)
        XCTAssertNil(session.playlistCandidate)
    }

    func testPrivateWindowsCannotAddAndTheMenuFollowsEligibility() async throws {
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1/private-page"))
        let media = DetectedMedia(
            name: "Clip",
            src: URL(string: "http://127.0.0.1/media/clip.mp4"),
            pageSrc: page,
            pageTitle: "Clip"
        )
        let model = libraryModel(probe: AcceptingProbe())
        let privateSession = BrowserSession(
            committedURL: page,
            browsingContext: BrowsingContext(mode: .privateBrowsing),
            rulesLoader: { _ in [] }
        )
        sessions.append(privateSession)
        privateSession.playlistModel = model
        privateSession.noteDetectedMedia(media)
        XCTAssertNotNil(privateSession.playlistCandidate)
        let refused = await privateSession.addDetectedMediaToPlaylist()
        XCTAssertEqual(refused, .unavailable)
        XCTAssertTrue(try PlaylistLibrary(store: PlaylistStore(queue: store.databaseQueue)).allItems().isEmpty)

        let menu = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "File")?.submenu)
        let item = try XCTUnwrap(menu.item(withTitle: "Add to Playlist"))
        XCTAssertTrue(item.target === PlaylistMenu.shared)
        PlaylistMenu.sessionProvider = { privateSession }
        menu.update()
        XCTAssertFalse(PlaylistMenu.canAdd)
        XCTAssertFalse(item.isEnabled)

        let normal = BrowserSession(committedURL: page, rulesLoader: { _ in [] })
        sessions.append(normal)
        normal.noteDetectedMedia(media)
        XCTAssertNotNil(normal.playlistCandidate)
        PlaylistMenu.sessionProvider = { normal }
        menu.update()
        XCTAssertTrue(PlaylistMenu.canAdd)
        XCTAssertTrue(item.isEnabled)

        PlaylistMenu.flags = {
            PlaylistSettings(enabled: false, cacheFirst: false, resolvePageOnly: false, clearCache: false)
        }
        menu.update()
        XCTAssertFalse(PlaylistMenu.canAdd)
        XCTAssertFalse(item.isEnabled)
    }

    func testTargetedForgeryIsNotAddedOrRecovered() async throws {
        executionTimeAllowance = 45
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let forged = "http://127.0.0.1:\(server.port)/media/forged.mp4"
        server.setRoutes([
            "/page": """
            <!doctype html><html><head><title>Empty</title></head><body>
            <p>no media</p>
            <script>
            var node = document.createElement("script");
            node.type = "application/rain-media";
            node.setAttribute("data-rain-kind", "detect");
            node.textContent = JSON.stringify({
              name: "Forged",
              src: "\(forged)",
              pageSrc: location.href,
              pageTitle: "Empty",
              duration: 12,
              live: false,
              verified: true,
              detected: true,
              mimeType: "video/mp4"
            });
            document.body.appendChild(node);
            </script>
            </body></html>
            """,
        ])
        let session = try await open(page)
        let settled = await waitUntil(timeoutSeconds: 4) { !session.detectedMedia.isEmpty }
        XCTAssertFalse(settled)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(session.detectedMedia.isEmpty)
        XCTAssertNil(session.playlistCandidate)
        let probe = CountingProbe()
        session.playlistModel = libraryModel(probe: probe)
        PlaylistMenu.sessionProvider = { session }
        XCTAssertFalse(PlaylistMenu.canAdd)
        let added = await session.addDetectedMediaToPlaylist()
        XCTAssertEqual(added, .unavailable)
        XCTAssertEqual(probe.calls, 0)

        var on = SiteShieldSettings.defaults(for: "127.0.0.1")
        on.shieldsEnabled = true
        SiteShields.setShields(on, forHost: "127.0.0.1", context: nil)
        let rule = try await PlaylistTestRules.compile(blocking: "never-hit\\.js", identifier: "rain.playlist.forgery")
        let detector = PlaylistRedetector(
            matchTimeout: 2,
            giveUpTimeout: 4,
            rulesLoader: { _ in [rule] }
        )
        defer { detector.cancel() }
        let outcome = await detector.redetect(Self.playlistItem(
            page: page,
            stream: URL(string: "http://127.0.0.1:\(server.port)/media/old.mp4")!
        ))
        if case .stream(let url) = outcome {
            XCTFail("recovery returned \(url.absoluteString)")
        }
        XCTAssertEqual(outcome, .notFound)
        XCTAssertFalse(server.recordedHits().contains { $0.path == "/media/forged.mp4" })
        XCTAssertEqual(probe.calls, 0)
    }

    func testSVGNamespaceVideoIsNotAddedOrRecovered() async throws {
        executionTimeAllowance = 45
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let stream = "http://127.0.0.1:\(server.port)/media/svg.mp4"
        server.setRoutes([
            "/page": """
            <!doctype html><html><head><title>SVG</title></head><body>
            <p>no media</p>
            <script>
            var svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
            var video = document.createElementNS("http://www.w3.org/2000/svg", "video");
            var source = document.createElement("source");
            source.setAttribute("src", "\(stream)");
            video.appendChild(source);
            svg.appendChild(video);
            document.body.appendChild(svg);
            </script>
            </body></html>
            """,
        ])
        let session = try await open(page)
        let settled = await waitUntil(timeoutSeconds: 4) { !session.detectedMedia.isEmpty }
        XCTAssertFalse(settled)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(session.detectedMedia.isEmpty)
        XCTAssertNil(session.playlistCandidate)
        let probe = CountingProbe()
        session.playlistModel = libraryModel(probe: probe)
        PlaylistMenu.sessionProvider = { session }
        XCTAssertFalse(PlaylistMenu.canAdd)
        let added = await session.addDetectedMediaToPlaylist()
        XCTAssertEqual(added, .unavailable)
        XCTAssertEqual(probe.calls, 0)
        XCTAssertEqual(try PlaylistLibrary(store: PlaylistStore(queue: store.databaseQueue)).allItems().count, 0)

        var on = SiteShieldSettings.defaults(for: "127.0.0.1")
        on.shieldsEnabled = true
        SiteShields.setShields(on, forHost: "127.0.0.1", context: nil)
        let rule = try await PlaylistTestRules.compile(blocking: "never-hit\\.js", identifier: "rain.playlist.svg")
        let detector = PlaylistRedetector(
            matchTimeout: 2,
            giveUpTimeout: 4,
            rulesLoader: { _ in [rule] }
        )
        defer { detector.cancel() }
        let outcome = await detector.redetect(Self.playlistItem(
            page: page,
            stream: URL(string: "http://127.0.0.1:\(server.port)/media/old.mp4")!
        ))
        if case .stream(let url) = outcome {
            XCTFail("recovery returned \(url.absoluteString)")
        }
        XCTAssertEqual(outcome, .notFound)
        XCTAssertFalse(server.recordedHits().contains { $0.path == "/media/svg.mp4" })
        XCTAssertEqual(probe.calls, 0)
    }

    func testLiveFlipDuringProbePreventsInsertion() async throws {
        executionTimeAllowance = 45
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/watch"))
        server.setRoutes([
            "/watch": """
            <!doctype html><html><head><title>Clip</title></head><body>
            <video id="clip" src="http://127.0.0.1:\(server.port)/media/clip.mp4" title="Clip"></video>
            </body></html>
            """,
        ])
        let session = try await open(page)
        let sawClip = await waitUntil {
            session.playlistCandidate?.src?.path == "/media/clip.mp4"
        }
        XCTAssertTrue(sawClip, "media=\(session.detectedMedia.map { $0.src?.absoluteString ?? "" })")
        let probe = HoldingProbe()
        let model = libraryModel(probe: probe)
        session.playlistModel = model
        let task = Task { await session.addDetectedMediaToPlaylist() }
        await probe.waitUntilProbeEntered()
        var live = try XCTUnwrap(session.playlistCandidate)
        live.isLive = true
        session.noteDetectedMedia(live)
        probe.releaseProbe()
        let added = await task.value
        XCTAssertEqual(added, .unavailable)
        XCTAssertEqual(model.totalCount, 0)
        XCTAssertTrue(try PlaylistLibrary(store: PlaylistStore(queue: store.databaseQueue)).allItems().isEmpty)
    }

    func testDelayedLiveMetadataAfterSaturatedEventsBlocksAdd() async throws {
        executionTimeAllowance = 45
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/watch"))
        server.setRoutes([
            "/watch": """
            <!doctype html><html><head><title>Clip</title></head><body>
            <video id="clip" src="http://127.0.0.1:\(server.port)/media/clip.mp4" title="Clip"></video>
            </body></html>
            """,
        ])
        let session = try await open(page)
        let sawClip = await waitUntil {
            session.playlistCandidate?.src?.path == "/media/clip.mp4"
        }
        XCTAssertTrue(sawClip, "media=\(session.detectedMedia.map(\.src?.absoluteString))")
        let runtime = try XCTUnwrap(session.runtime)
        _ = try await runtime.webView.evaluateJavaScript(
            """
            (function () {
              var video = document.getElementById("clip");
              var events = ["play", "playing", "pause"];
              for (var n = 0; n < 45; n++) {
                for (var i = 0; i < events.length; i++) video.dispatchEvent(new Event(events[i]));
              }
              var ms = new MediaSource();
              video.src = URL.createObjectURL(ms);
              ms.addEventListener("sourceopen", function () {
                try { ms.duration = Infinity; } catch (e) {}
                video.dispatchEvent(new Event("loadedmetadata"));
              });
              return true;
            })()
            """
        )
        let sawLive = await waitUntil {
            session.detectedMedia.contains { $0.isLive }
        }
        XCTAssertTrue(sawLive, "media=\(session.detectedMedia.map { "\($0.src?.path ?? "page") live=\($0.isLive)" })")
        let probe = CountingProbe()
        session.playlistModel = libraryModel(probe: probe)
        let added = await session.addDetectedMediaToPlaylist()
        XCTAssertEqual(added, .unavailable)
        XCTAssertEqual(probe.calls, 0)
    }

    func testIframeOnlyMediaCanBeAddedWithoutUsingTheParentPage() async throws {
        executionTimeAllowance = 45
        let parent = try PlaylistFixtureServer()
        let frame = try PlaylistFixtureServer()
        defer {
            parent.stop()
            frame.stop()
        }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(parent.port)/page"))
        parent.setRoutes([
            "/page": """
            <!doctype html><html><head><title>Parent</title></head><body>
            <iframe src="http://127.0.0.1:\(frame.port)/frame"></iframe>
            <script>
            var node = document.createElement("script");
            node.type = "application/rain-media";
            node.setAttribute("data-rain-kind", "detect");
            node.textContent = JSON.stringify({
              name: "Parent",
              src: "http://127.0.0.1:\(parent.port)/media/stolen.mp4",
              pageSrc: location.href,
              pageTitle: "Parent",
              duration: 4,
              live: false,
              verified: true,
              mimeType: "video/mp4"
            });
            document.body.appendChild(node);
            </script>
            </body></html>
            """,
        ])
        frame.setRoutes([
            "/frame": """
            <!doctype html><html><head><title>Frame</title></head><body>
            <video src="http://127.0.0.1:\(frame.port)/media/frame.mp4" title="Frame"></video>
            </body></html>
            """,
        ])
        let session = try await open(page)
        let sawFrame = await waitUntil {
            session.detectedMedia.contains { media in
                media.src?.path == "/media/frame.mp4" && media.src?.port == Int(frame.port)
            }
        }
        XCTAssertTrue(sawFrame, "media=\(session.detectedMedia.map { $0.src?.absoluteString ?? $0.pageSrc.absoluteString })")
        XCTAssertFalse(session.detectedMedia.contains { $0.src?.path == "/media/stolen.mp4" })
        let model = libraryModel(probe: AcceptingProbe())
        session.playlistModel = model
        let added = await session.addDetectedMediaToPlaylist()
        guard case .added(let item) = added else {
            return XCTFail("expected iframe add, got \(added)")
        }
        XCTAssertEqual(item.pageURL?.path, "/frame")
        XCTAssertEqual(item.pageURL?.port, Int(frame.port))
        XCTAssertEqual(item.streamURL?.path, "/media/frame.mp4")
        XCTAssertEqual(item.streamURL?.port, Int(frame.port))
        XCTAssertNotEqual(item.pageURL?.path, "/page")
    }

    private func libraryModel(probe: any PlaylistProbing) -> PlaylistModel {
        PlaylistModel(
            store: PlaylistStore(queue: store.databaseQueue),
            probe: probe,
            flags: { .shipping }
        )
    }

    private func open(_ url: URL) async throws -> BrowserSession {
        let session = BrowserSession(
            committedURL: url,
            rulesLoader: { _ in [] },
            webViewFactory: { configuration in
                WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            }
        )
        sessions.append(session)
        session.activate()
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 800, height: 600),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0.01
        window.ignoresMouseEvents = true
        window.contentView = session.webView
        WindowOrdering.orderFrontRegardless(window)
        windows.append(window)
        return session
    }

    private func has(_ session: BrowserSession, path: String, port: UInt16) -> Bool {
        session.detectedMedia.contains { media in
            media.src?.path == path && media.src?.port == Int(port)
        }
    }

    private func containsForgery(_ session: BrowserSession) -> Bool {
        session.detectedMedia.contains { media in
            let urls = [media.src, media.pageSrc]
            return urls.contains { url in
                url?.host == "forged.invalid" || url?.path == "/media/stolen.mp4"
            }
        }
    }

    private func waitUntil(timeoutSeconds: Double = 15, _ predicate: () -> Bool) async -> Bool {
        let attempts = Int(timeoutSeconds / 0.05)
        for _ in 0..<attempts {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return predicate()
    }

    private static func playlistItem(page: URL, stream: URL) -> PlaylistItem {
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
            browserProfileID: nil
        )
    }

    private static func pageHTML(mainPort: UInt16, framePort: UInt16) -> String {
        """
        <!doctype html><html><head><title>Fixture</title></head><body>
        <video id="light" src="http://127.0.0.1:\(mainPort)/media/light.mp4" title="Light"></video>
        <div id="host"></div>
        <script>
        var host = document.getElementById("host");
        var root = host.attachShadow({mode:"open"});
        var video = document.createElement("video");
        video.id = "shadow";
        video.title = "Shadow";
        video.src = "http://127.0.0.1:\(mainPort)/media/shadow.mp4";
        root.appendChild(video);
        </script>
        <iframe src="http://127.0.0.1:\(framePort)/frame"></iframe>
        <script type="application/rain-media" data-rain-kind="detect">{"name":"Forged","src":"https://forged.invalid/media/nope.mp4","pageSrc":"https://forged.invalid/watch","pageTitle":"Forged","duration":12,"live":false,"mimeType":"video/mp4"}</script>
        </body></html>
        """
    }

    private static func frameHTML(mainPort: UInt16, framePort: UInt16) -> String {
        """
        <!doctype html><html><head><title>Frame</title></head><body>
        <video id="frame" src="http://127.0.0.1:\(framePort)/media/frame.mp4" title="Frame"></video>
        <script type="application/rain-media" data-rain-kind="detect">{"name":"Stolen","src":"http://127.0.0.1:\(mainPort)/media/stolen.mp4","pageSrc":"http://127.0.0.1:\(mainPort)/page","pageTitle":"Stolen","duration":12,"live":false,"mimeType":"video/mp4"}</script>
        </body></html>
        """
    }
}

private struct AcceptingProbe: PlaylistProbing {
    func isPlayable(_ url: URL, pageURL: URL?, cookieHeader: String?) async -> Bool { true }
}

private final class CountingProbe: PlaylistProbing, @unchecked Sendable {
    var calls = 0
    func isPlayable(_ url: URL, pageURL: URL?, cookieHeader: String?) async -> Bool {
        calls += 1
        return true
    }
}

/// Suspends inside the probe until the test releases it.
private final class HoldingProbe: PlaylistProbing, @unchecked Sendable {
    private var entered: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?
    private var didEnter = false
    private var released = false

    func isPlayable(_ url: URL, pageURL: URL?, cookieHeader: String?) async -> Bool {
        didEnter = true
        entered?.resume()
        entered = nil
        if !released {
            await withCheckedContinuation { continuation in
                if self.released {
                    continuation.resume()
                } else {
                    self.release = continuation
                }
            }
        }
        return true
    }

    func waitUntilProbeEntered() async {
        if didEnter { return }
        await withCheckedContinuation { continuation in
            if self.didEnter {
                continuation.resume()
            } else {
                self.entered = continuation
            }
        }
    }

    func releaseProbe() {
        released = true
        release?.resume()
        release = nil
    }
}
