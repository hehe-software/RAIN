// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import CryptoKit
import WebKit
import XCTest
@testable import RainMac

extension SessionStateSeal {
    /// The one key tests that keep session state on disk share, as one Mac's keychain would.
    static let testing = SessionStateSeal.fixed(SymmetricKey(size: .bits256))
}

@MainActor
final class SessionStateStaysSealedFlowTests: XCTestCase {
    /// mac-session-state-at-rest. WebKit's session state keeps a POSTed form's body in clear (the
    /// form-profiles probe, macOS 26.7.3), and Rain used to write it to a plain sidecar that
    /// `stable.sh` backups copied out of the container. Through a real session, runtime,
    /// password page and store: the sidecar is sealed and restore still works; another key or a
    /// changed byte restores nothing; an older Rain's plain sidecar is read once and sealed in
    /// place; a build without a key keeps none; a password fill stops capture for that web
    /// view's life, while Back alone doesn't.
    func testPostedFormStaysSealedAndRestoreStillWorks() async throws {
        executionTimeAllowance = 120
        XCTAssertNil(SessionStateSeal.thisBuild, "the test host has no forms group, so it never names a real key")
        let marker = "POSTED-P9876543"
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        server.setRoutes([
            "/form": "<title>Form</title><form id=f method=post action='/sent'><input name=passport value='\(marker)'></form>",
            "/sent": "<title>Sent</title><p>Sent</p>",
            "/away": "<title>Away</title><p>Away</p>",
            "/login": """
            <title>Login</title><form method=post action='/signed-in'><input id=u name=u autocomplete=username>\
            <input id=p name=p type=password autocomplete=current-password><button>Sign in</button></form>
            """,
            "/signed-in": "<title>Signed in</title><p>In</p>",
        ], cacheable: false)
        func page(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(server.port)\(path)")! }
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("sealed-session-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let sessionURL = root.appendingPathComponent("session.json")
        let sidecar = sessionURL.appendingPathExtension("interaction-state")
        var windows: [NSWindow] = []
        var tabs: [BrowserSession] = []
        defer {
            for tab in tabs { tab.close() }
            for window in windows { window.orderOut(nil); window.close() }
        }
        func tab(id: UUID = UUID(), at url: URL? = nil, state: SessionInteractionState? = nil) throws -> BrowserSession {
            let session = BrowserSession(id: id, committedURL: url, rulesLoader: { _ in [] })
            session.installInteractionState(state)
            session.activate()
            let web = try XCTUnwrap(session.webView)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            web.frame = window.contentView?.bounds ?? .zero
            window.contentView?.addSubview(web)
            windows.append(window)
            tabs.append(session)
            return session
        }
        func load(_ path: String, in session: BrowserSession) async throws {
            session.enqueueLoad(page(path))
            try await settled(session, at: path)
        }
        func settled(_ session: BrowserSession, at path: String) async throws {
            try await eventually("\(path) loaded") {
                session.webView?.url?.path == path && session.webView?.isLoading == false && session.committedURL?.path == path
            }
        }
        func snapshot(_ id: UUID, at url: URL, _ state: SessionInteractionState?) throws -> SessionSnapshot2 {
            let space = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
            var snapshot = try SessionSnapshot2(
                windows: [Session2Window(id: UUID(), frame: nil, space: space)],
                spaces: [try Session2SpaceState(space: space, tabs: [try Session2Tab(id: id, url: url)],
                                                pinnedTabs: [], selectedTabID: id, splits: [])],
                essentials: [])
            snapshot.interactionStates[id] = state
            return snapshot
        }
        func holds(_ data: Data, _ text: String) -> Bool {
            [text.data(using: .utf8)!, text.data(using: .utf16LittleEndian)!, text.data(using: .utf16BigEndian)!]
                .contains { data.range(of: $0) != nil }
        }

        // A form sent by POST, then the tab moves on. The positive control: the server saw the
        // POST, and the state Rain captures holds its body in clear.
        let posting = try tab()
        try await load("/form", in: posting)
        _ = try await posting.webView?.evaluateJavaScript("f.submit(); 1")
        try await settled(posting, at: "/sent")
        try await load("/away", in: posting)
        XCTAssertTrue(server.recordedHits().contains { $0.method == "POST" && $0.path == "/sent" })
        let captured = try XCTUnwrap(posting.captureInteractionState())
        XCTAssertTrue(holds(captured.data, marker), "WebKit keeps the POST body: the reason for sealing")
        let id = posting.id

        // Sealed on disk: no form value, and none of the tab's history, in any file of the folder.
        let store = SessionStoreOf<SessionSnapshot2>(fileURL: sessionURL, debounceNanoseconds: 60_000_000_000, seal: .testing)
        let saved = try snapshot(id, at: page("/away"), captured)
        try await store.schedule(saved)
        try await store.flush()
        let sealed = try Data(contentsOf: sidecar)
        XCTAssertTrue(SessionStateSeal.isSealed(sealed))
        XCTAssertFalse(holds(sealed, "/sent"), "the history's addresses are sealed too")
        for name in try files.contentsOfDirectory(atPath: root.path) {
            XCTAssertFalse(holds(try Data(contentsOf: root.appendingPathComponent(name)), marker), name)
        }

        // A relaunch with the same key restores the page with its back list.
        let loaded = try await SessionStoreOf<SessionSnapshot2>(fileURL: sessionURL, seal: .testing).load()
        let restoredState = try XCTUnwrap(loaded?.interactionStates[id])
        XCTAssertEqual(restoredState, captured)
        let restored = try tab(id: id, at: page("/away"), state: restoredState)
        try await eventually("restored with history") {
            restored.webView?.title == "Away" && restored.canGoBack && restored.webView?.isLoading == false
        }
        XCTAssertEqual(restored.webView?.backForwardList.backItem?.url.path, "/sent")

        // Another key (another build's, or a keychain made again), or one changed byte: nothing.
        let foreign = try await SessionStoreOf<SessionSnapshot2>(fileURL: sessionURL, seal: .fixed(SymmetricKey(size: .bits256))).load()
        XCTAssertEqual(foreign?.interactionStates.isEmpty, true)
        var tampered = sealed
        tampered[tampered.count - 1] ^= 1
        try tampered.write(to: sidecar)
        let changed = try await SessionStoreOf<SessionSnapshot2>(fileURL: sessionURL, seal: .testing).load()
        XCTAssertEqual(changed?.interactionStates.isEmpty, true)

        // An older Rain's plain sidecar: restored once, sealed in place before anything else runs.
        // The pins migration's plain copy, which nothing reads, goes.
        struct LegacyEnvelope: Codable {
            let sessionDigest: Data
            let sessionStamp: Date?
            let states: [UUID: SessionInteractionState]
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let stamp = try files.attributesOfItem(atPath: sessionURL.path)[.modificationDate] as? Date
        let plain = try encoder.encode(LegacyEnvelope(
            sessionDigest: Data(SHA256.hash(data: try Data(contentsOf: sessionURL))), sessionStamp: stamp, states: [id: captured]))
        XCTAssertTrue(SessionStateSeal.isPlain(plain) && holds(plain, marker), "the format older Rain wrote")
        let pinsCopy = root.appendingPathComponent("session.pre-pins.json.interaction-state")
        try plain.write(to: sidecar)
        try plain.write(to: pinsCopy)
        let upgraded = try await SessionStoreOf<SessionSnapshot2>(fileURL: sessionURL, seal: .testing).load()
        XCTAssertEqual(upgraded?.interactionStates[id], captured)
        let resealed = try Data(contentsOf: sidecar)
        XCTAssertTrue(SessionStateSeal.isSealed(resealed))
        XCTAssertFalse(holds(resealed, marker))
        XCTAssertFalse(files.fileExists(atPath: pinsCopy.path))
        let again = try await SessionStoreOf<SessionSnapshot2>(fileURL: sessionURL, seal: .testing).load()
        XCTAssertEqual(again?.interactionStates[id], captured, "read sealed from now on")

        // A load that fails still leaves nothing plain: the sidecar beside an unreadable session
        // is sealed in place, kept for recovery.
        let broken = root.appendingPathComponent("broken.json")
        try Data("not a session".utf8).write(to: broken)
        try plain.write(to: broken.appendingPathExtension("interaction-state"))
        let brokenLoad = try? await SessionStoreOf<SessionSnapshot2>(fileURL: broken, seal: .testing).load()
        XCTAssertNil(brokenLoad)
        XCTAssertTrue(SessionStateSeal.isSealed(try Data(contentsOf: broken.appendingPathExtension("interaction-state"))))

        // A build without a key (the test host's default): a plain sidecar is read once and
        // removed; a save writes none; a relaunch restores the tab at its address.
        try plain.write(to: sidecar)
        let keyless = SessionStoreOf<SessionSnapshot2>(fileURL: sessionURL, debounceNanoseconds: 60_000_000_000, seal: nil)
        let once = try await keyless.load()
        XCTAssertEqual(once?.interactionStates[id], captured)
        XCTAssertFalse(files.fileExists(atPath: sidecar.path))
        try await keyless.schedule(saved)
        try await keyless.flush()
        XCTAssertFalse(files.fileExists(atPath: sidecar.path), "no key, no sidecar")
        let bare = try await keyless.load()
        XCTAssertEqual(bare?.interactionStates.isEmpty, true)
        let fallback = try tab(at: page("/away"), state: bare?.interactionStates[id])
        try await eventually("restored at its address") { fallback.webView?.title == "Away" && fallback.webView?.isLoading == false }
        XCTAssertFalse(fallback.canGoBack)

        // A password fill stops capture for the web view's life. Back alone doesn't, though it
        // raises the password page's own reason.
        let previous = RainPasswords.useForTesting(store: InMemoryCredentialStore(), neverSave: RainPasswords.neverSave,
                                                   authenticator: StubLoginAuthenticator(result: true))
        defer { previous() }
        let origin = try XCTUnwrap(LoginOrigin(scheme: "http", host: "127.0.0.1", port: Int(server.port)))
        _ = try await RainPasswords.store.save(NewLogin(origin: origin, username: "fixture-user", password: "fixture-password"))
        let logins = try await RainPasswords.store.logins(for: origin)
        let login = try XCTUnwrap(logins.first)
        let signing = try tab()
        try await load("/away", in: signing)
        try await load("/login", in: signing)
        signing.goBack()
        try await settled(signing, at: "/away")
        XCTAssertTrue(signing.isSensitive, "a history navigation raises .password")
        XCTAssertNotNil(signing.captureInteractionState(), "Back alone keeps capture")
        signing.goForward()
        try await settled(signing, at: "/login")
        XCTAssertNotNil(signing.captureInteractionState())
        let passwords = try XCTUnwrap(signing.runtime?.passwordPage)
        _ = try await signing.webView?.evaluateJavaScript("document.getElementById('u').focus(); 1")
        try await eventually("the field is offered") { passwords.focus != nil }
        await passwords.choose(login)
        let filled = try await signing.webView?.evaluateJavaScript("document.getElementById('p').value") as? String
        XCTAssertEqual(filled, "fixture-password")
        XCTAssertNil(signing.captureInteractionState(), "a fill stops capture")
        _ = try await signing.webView?.evaluateJavaScript("document.forms[0].submit(); 1")
        try await settled(signing, at: "/signed-in")
        XCTAssertTrue(server.recordedHits().contains { $0.method == "POST" && $0.path == "/signed-in" })
        try await load("/away", in: signing)
        XCTAssertNil(signing.captureInteractionState(), "across later navigations of that web view")
        // Sleep and wake: a fresh web view, an empty list, and capture again.
        signing.unload(resumingAt: nil)
        signing.activate()
        try await load("/sent", in: signing)
        XCTAssertNotNil(signing.captureInteractionState())
    }

    private func eventually(_ what: String, within seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
