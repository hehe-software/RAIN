// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Network
import Security
import WebKit
import XCTest
@testable import RainMac

/// mac-certificate-warnings, through real WebKit loads from a local TLS server with a
/// self-signed certificate. Regression: a company site whose root this
/// Mac doesn't trust was a dead end, with no way through.
@MainActor
final class CertificateWarningFlowTests: XCTestCase {
    func testVisitAnywayTrustsOneCertificateForOneProfileOnly() async throws {
        executionTimeAllowance = 120
        let server = try await SelfSignedServer.start()
        defer { server.stop() }
        let url = try XCTUnwrap(URL(string: "https://localhost:\(server.port)/"))
        let profile = UUID()

        // The warning: Retry stays, and the page names the site with its port. The owner's tab
        // and the agent's share one store, as tabs of one profile do, so WebKit can reuse the
        // owner's connection for the agent without asking about the certificate again.
        let shared = WKWebsiteDataStore.nonPersistent()
        let first = session(BrowsingContext(mode: .normal, profileID: profile), store: shared)
        defer { first.close() }
        first.enqueueLoad(url)
        try await eventually { first.failedLoad?.certificate != nil }
        XCTAssertEqual(first.failedLoad?.title, "This connection isn't private")
        XCTAssertTrue(first.failedLoad?.message.contains("localhost:\(server.port)") == true)
        XCTAssertNotEqual(first.committedURL, url, "nothing from the site loaded")

        // An agent tab never passes and never uses an exception.
        let agent = session(BrowsingContext(mode: .normal, profileID: profile), store: shared, agentHeld: true)
        defer { agent.close() }
        agent.enqueueLoad(url)
        try await eventually { agent.failedLoad?.certificate != nil }
        agent.visitDespiteCertificate()

        // Visit Anyway loads the page, which never shows Secure.
        first.visitDespiteCertificate()
        try await eventually { first.committedURL == url && first.failedLoad == nil && first.title == "Private" }
        XCTAssertEqual(first.connectionSecurity, .notSecure)
        XCTAssertNotNil(first.serverTrust, "the certificate stays available to show")

        // The same profile's other tabs pass; the agent tab and a private window don't.
        let sibling = session(BrowsingContext(mode: .normal, profileID: profile))
        defer { sibling.close() }
        sibling.enqueueLoad(url)
        try await eventually { sibling.committedURL == url && sibling.title == "Private" }
        let incognito = session(BrowsingContext(mode: .privateBrowsing))
        defer { incognito.close() }
        incognito.enqueueLoad(url)
        try await eventually { incognito.failedLoad?.certificate != nil }
        agent.reload()
        XCTAssertNil(agent.failedLoad, "the retry started")
        try await eventually { agent.agentEvents.contains("certificate_refused") && !agent.isPageLoading }
        XCTAssertNotEqual(agent.committedURL, url, "the agent never opens the passed site")

        // Only that certificate: another one on the same host and port is refused again.
        let context = BrowsingContext(mode: .normal, profileID: profile)
        let shown = try XCTUnwrap(first.serverTrust)
        XCTAssertTrue(CertificateExceptions.allows(shown, host: "LOCALHOST", port: Int(server.port), in: context))
        XCTAssertFalse(CertificateExceptions.allows(shown, host: "localhost", port: Int(server.port) + 1, in: context))
        XCTAssertFalse(CertificateExceptions.allows(try SelfSignedServer.otherTrust(), host: "localhost",
                                                    port: Int(server.port), in: context))
    }

    /// mac-certificate-remember.
    func testAlwaysVisitSurvivesARelaunchAndCanBeForgotten() async throws {
        executionTimeAllowance = 120
        CertificateExceptions.resetForTesting()
        defer { CertificateExceptions.resetForTesting() }
        let server = try await SelfSignedServer.start()
        defer { server.stop() }
        let url = try XCTUnwrap(URL(string: "https://localhost:\(server.port)/"))
        let port = Int(server.port)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rain-cert-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("library.sqlite")
        let library = try await BrowserLibraryStore.open(at: database)
        CertificateExceptions.install(library.certificateExceptions)
        let context = BrowsingContext(mode: .normal)

        // The warning in a real window, so the keys go through the window's own route.
        let workspace = BrowserWorkspace(mode: .normal, sessionFactory: { id, url in
            BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: .normal),
                           rulesLoader: { _ in [] }, webViewFactory: { configuration in
                configuration.websiteDataStore = .nonPersistent()
                return WKWebView(frame: .zero, configuration: configuration)
            })
        }, sidebarWidths: SidebarWidthStore(defaults: TestHostIsolation.defaults))
        workspaces.append(workspace)
        let controller = try workspace.newWindow()
        let window = try XCTUnwrap(controller.window)
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: false)
        let tab = controller.session
        tab.addressText = url.absoluteString
        tab.submitAddress()
        try await eventually { tab.failedLoad?.certificate != nil }
        controller.toolbarAddress.endEditing()
        try await eventually {
            ["retryFailedLoad", "showFailedCertificate", "visitDespiteCertificate", "alwaysVisitDespiteCertificate"]
                .allSatisfy { self.button($0, in: window.contentView)?.isHidden == false }
        }
        XCTAssertEqual(button("retryFailedLoad", in: window.contentView)?.keyEquivalent, "\r", "Return is Retry, and only Retry")
        XCTAssertEqual(button("alwaysVisitDespiteCertificate", in: window.contentView)?.keyEquivalent, "")

        // A private window and an agent tab are never offered Always Visit.
        let incognito = session(BrowsingContext(mode: .privateBrowsing))
        defer { incognito.close() }
        incognito.enqueueLoad(url)
        try await eventually { incognito.failedLoad?.certificate != nil }
        XCTAssertTrue(incognito.canVisitDespiteCertificate)
        XCTAssertFalse(incognito.canAlwaysVisitDespiteCertificate)
        incognito.alwaysVisitDespiteCertificate()
        let agent = session(context, agentHeld: true)
        defer { agent.close() }
        agent.enqueueLoad(url)
        try await eventually { agent.failedLoad?.certificate != nil }
        agent.alwaysVisitDespiteCertificate()
        XCTAssertTrue(CertificateExceptions.allRememberedCertificates().isEmpty)

        // The key's guards. In the warning's first second ⌥A is swallowed and trusts nothing
        // (a key typed at the page that was there a moment ago); so is a held key's repeat.
        if !window.isKeyWindow { window.makeKey() }
        window.makeFirstResponder(nil)
        BrowserWindowController.certificateKeyDelay = 3600
        defer { BrowserWindowController.certificateKeyDelay = 1 }
        XCTAssertTrue(controller.testingRouteCertificateWarningKey(try key("a", code: 0, in: window)))
        BrowserWindowController.certificateKeyDelay = 0
        XCTAssertTrue(controller.testingRouteCertificateWarningKey(try key("a", code: 0, repeating: true, in: window)))
        // Another letter, and any key while a field has the keyboard, are not the warning's.
        XCTAssertFalse(controller.testingRouteCertificateWarningKey(try key("x", code: 7, in: window)))
        let field = NSTextField(string: "typing")
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        XCTAssertFalse(controller.testingRouteCertificateWarningKey(try key("a", code: 0, in: window)))
        field.removeFromSuperview()
        window.makeFirstResponder(nil)
        XCTAssertTrue(CertificateExceptions.allRememberedCertificates().isEmpty)
        XCTAssertNotNil(tab.failedLoad, "nothing was trusted yet")

        // ⌥A, by key position on a non-Latin layout: the page loads and the site is listed.
        if !window.isKeyWindow { window.makeKey() }
        XCTAssertTrue(controller.testingRouteCertificateWarningKey(try key("ф", code: 0, in: window)))
        try await eventually { tab.committedURL == url && tab.failedLoad == nil && tab.title == "Private" }
        XCTAssertEqual(tab.connectionSecurity, .notSecure)
        let kept = try XCTUnwrap(CertificateExceptions.allRememberedCertificates().first)
        XCTAssertEqual([kept.host, "\(kept.port)", kept.subject], ["localhost", "\(port)", "Rain test a"])

        // A relaunch: memory is empty, and the database alone brings the site back.
        CertificateExceptions.resetForTesting()
        let relaunched = session(context)
        defer { relaunched.close() }
        relaunched.enqueueLoad(url)
        try await eventually { relaunched.failedLoad?.certificate != nil }
        let reopened = try await BrowserLibraryStore.open(at: database)
        CertificateExceptions.install(reopened.certificateExceptions)
        relaunched.reload()
        try await eventually { relaunched.committedURL == url && relaunched.title == "Private" }

        // The profile's private window still warns, and an agent tab refuses the site.
        let later = session(BrowsingContext(mode: .privateBrowsing))
        defer { later.close() }
        later.enqueueLoad(url)
        try await eventually { later.failedLoad?.certificate != nil }
        XCTAssertFalse(later.failedCertificateChanged)
        XCTAssertTrue(CertificateExceptions.hasAny(host: "localhost", port: port, in: context))

        // Another certificate on the same host and port warns, and is named as a change.
        let other = try SelfSignedServer.otherTrust()
        XCTAssertFalse(CertificateExceptions.allows(other, host: "localhost", port: port, in: context))
        XCTAssertTrue(CertificateExceptions.differsFromRemembered(other, host: "localhost", port: port, in: context))
        // Always Visit on it replaces the first: one certificate per host and port.
        XCTAssertTrue(CertificateExceptions.remember(other, host: "localhost", port: port, in: context))
        XCTAssertEqual(CertificateExceptions.allRememberedCertificates().map(\.subject), ["Rain test b"])
        XCTAssertFalse(CertificateExceptions.allows(try XCTUnwrap(relaunched.serverTrust), host: "localhost", port: port, in: context))

        // Forget: gone from memory and from the database.
        XCTAssertTrue(CertificateExceptions.forget(try XCTUnwrap(CertificateExceptions.allRememberedCertificates().first)))
        XCTAssertFalse(CertificateExceptions.hasAny(host: "localhost", port: port, in: context))
        XCTAssertTrue(reopened.certificateExceptions.all().isEmpty)
        let fresh = session(context)
        defer { fresh.close() }
        fresh.enqueueLoad(url)
        try await eventually { fresh.failedLoad?.certificate != nil }
    }

    private var workspaces: [BrowserWorkspace] = []

    override func tearDown() async throws {
        var closing = workspaces
        workspaces.removeAll()
        await UIReviewSnapshots.release(&closing)
    }

    private func button(_ identifier: String, in root: NSView?) -> NSButton? {
        guard let root else { return nil }
        if let button = root as? NSButton, button.identifier?.rawValue == identifier { return button }
        for child in root.subviews { if let found = button(identifier, in: child) { return found } }
        return nil
    }

    private func key(_ characters: String, code: UInt16, repeating: Bool = false, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option, timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, characters: characters,
                                       charactersIgnoringModifiers: characters, isARepeat: repeating, keyCode: code))
    }

    private func session(_ context: BrowsingContext, store: WKWebsiteDataStore = .nonPersistent(),
                         agentHeld: Bool = false) -> BrowserSession {
        let session = BrowserSession(browsingContext: context, rulesLoader: { _ in [] }, webViewFactory: { config in
            config.websiteDataStore = store
            return WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
        }, pageTextDefaults: TestHostIsolation.defaults, readerDefaults: TestHostIsolation.defaults)
        session.agentHeld = agentHeld
        session.activate()
        return session
    }

    private func eventually(within seconds: TimeInterval = 15, line: UInt = #line,
                            _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out", line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// A TLS listener on loopback with a throwaway self-signed identity (CN "Rain test a",
/// for localhost and 127.0.0.1), imported in memory only, never into a keychain.
private final class SelfSignedServer {
    let port: UInt16
    private let listener: NWListener

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    func stop() { listener.cancel() }

    @MainActor
    static func start() async throws -> SelfSignedServer {
        let p12 = try XCTUnwrap(Data(base64Encoded: identityP12))
        var items: CFArray?
        let options = [kSecImportExportPassphrase: "rain", kSecImportToMemoryOnly: true] as [CFString: Any]
        XCTAssertEqual(SecPKCS12Import(p12 as CFData, options as CFDictionary, &items), errSecSuccess)
        let first = try XCTUnwrap((items as? [[String: Any]])?.first)
        let identity = first[kSecImportItemIdentity as String] as! SecIdentity
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, try XCTUnwrap(sec_identity_create(identity)))
        let listener = try NWListener(using: NWParameters(tls: tls, tcp: .init()), on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            serve(connection)
        }
        let ready = AsyncStream<UInt16?> { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.yield(listener.port?.rawValue); continuation.finish()
                case .failed, .cancelled: continuation.yield(nil); continuation.finish()
                default: break
                }
            }
        }
        listener.start(queue: .main)
        var port: UInt16?
        for await value in ready { port = value }
        return SelfSignedServer(listener: listener, port: try XCTUnwrap(port, "listener ready"))
    }

    /// Keep-alive, so WebKit can reuse a connection across tabs of one store.
    private static func serve(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, error in
            guard error == nil, let data, !data.isEmpty else { connection.cancel(); return }
            let body = "<title>Private</title>ok"
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                if done { connection.cancel() } else { serve(connection) }
            })
        }
    }

    /// A trust for a second self-signed certificate (CN "Rain test b") on the same names.
    static func otherTrust() throws -> SecTrust {
        let der = try XCTUnwrap(Data(base64Encoded: otherCertificate))
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, "localhost" as CFString), &trust),
                       errSecSuccess)
        return try XCTUnwrap(trust)
    }

    private static let identityP12 =
        "MIIDigIBAzCCA0gGCSqGSIb3DQEHAaCCAzkEggM1MIIDMTCCAicGCSqGSIb3DQEHBqCCAhgwggIUAgEAMIICDQYJKoZIhvcN" +
        "AQcBMBwGCiqGSIb3DQEMAQYwDgQI2JBUPyh1faACAggAgIIB4AwfE67QQ1OC/fcEjdEG1Ga4YVQAbwC9D76WX/GwzpJO9NZU" +
        "vYM0eHoAVEx+KZCLtgBPik/ronIQ61rzWTi0MFMCw18+Tyysa5bF+HVRBPwE7FUt5d1K6bB6ZmMZhtIphkc2dr9Stz9BVgyb" +
        "OeD1OcIyC2xFfBDThi2w1SbTn+6w19sciRrbj4SaQ3DJwPxw/UFg7ShnxPTKLbdROWPW5IyMrLnfTpWHq3CLa4O5Zi3fWS+7" +
        "kPCfPkoqubeDQcdcErVIlrvcjojNzAjnoHlTo/ZKk8S4D51YHGhdQXl9OlAvmsR+KueKFEUBqVXF4gBY+yMXeytTGOM7G1nJ" +
        "4J49PAN+bTqQTD5Vw38oJ+ZejTb0sTxs7ZTq/CQb1EbZDfkmJRMTVLcfoHzebxnhxb5P4+RAFB5rSutyPk+M7KbLdr3gk3Vo" +
        "HrNP9WSBda02RJhZaWRtQWoZd+ZGN9LTmPdrDTA0dnHRNtL74qLd5Dc0hIPgiSVC9icGwBRY3UjvBKLCKxzsMN5GQwtDiCHO" +
        "MuAF4xtUyPfkokvJN2KTHoBTlcBh00EtLcv7gOROXaQ3fmFeuU6tyQ72ExmzCTF3gPiedcmzDq1o4pYwHBSJ9+wrdlDMG6v5" +
        "ruoVP1GzSj7kHBQNfTCCAQIGCSqGSIb3DQEHAaCB9ASB8TCB7jCB6wYLKoZIhvcNAQwKAQKggbQwgbEwHAYKKoZIhvcNAQwB" +
        "AzAOBAgn0UUzJD7nBAICCAAEgZC7ZjOjBEAgOx8ko41qe2WQMEYIap/ltP1cdCEUx6w2Y2F2F3upy445VoEpVR2YeXIwPj4u" +
        "RKfQWDaTpJpDqKR5ix8L6gTe4YxyVSr6KEVqV/VyaJ2o4GbYn8N4mUoZoqh+r0EIGb4GUlz9eG/QsKiGXj0YFrskGswEXaJn" +
        "Dus1dDLbQ3Ttjvv+HdzgwOphpwUxJTAjBgkqhkiG9w0BCRUxFgQU8a+jhC62RcYIj6G+d1OyfIBo91EwOTAhMAkGBSsOAwIa" +
        "BQAEFODANFVcIi8q1u0ObqT1K9yGnPddBBCHzQsTP+RdjpnXqTCdve45AgIIAA=="

    private static let otherCertificate =
        "MIIBfzCCASSgAwIBAgIUaNhkSBXvfbGphfIeE+5LCVg/Sj4wCgYIKoZIzj0EAwIwFjEUMBIGA1UEAwwLUmFpbiB0ZXN0IGIw" +
        "IBcNMjYxMjAxMDcxNjA4WhgPMjA3NjExMTgwNzE2MDhaMBYxFDASBgNVBAMMC1JhaW4gdGVzdCBiMFkwEwYHKoZIzj0CAQYI" +
        "KoZIzj0DAQcDQgAE6yg46K7fhMU/vunuRm9xhwhz+66AozMAJseuj0pe/bWqzCsWgow+GdtaQ1soJjt4QR/+/DjoX8jlqUL6" +
        "1nm6j6NOMEwwHQYDVR0OBBYEFIVpGqQHyRopPO3v6tzg7iEr6XXvMA8GA1UdEwEB/wQFMAMBAf8wGgYDVR0RBBMwEYIJbG9j" +
        "YWxob3N0hwR/AAABMAoGCCqGSM49BAMCA0kAMEYCIQD+LohmMAB9me484uMD4odlwoPNVPfbUOsobpYFMG7pKwIhAN7ydR+8" +
        "RyE179wVt9cZa8yCe1hh4BZdI4fKi35reRJN"
}
