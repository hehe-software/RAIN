// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Network
import WebKit
import XCTest
@testable import RainMac

/// mac-proxy: a profile's proxy is validated, saved per profile, and set on the data store
/// WebKit uses for that profile only.
@MainActor
final class ProfileProxyTests: XCTestCase {
    private var suite = ""

    override func tearDown() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testProxyIsValidatedSavedPerProfileAndSetOnItsStore() throws {
        suite = "rain.proxy.tests.\(UUID().uuidString)"
        let store = ProfileProxyStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let work = UUID(), personal = UUID()
        XCTAssertEqual(store.proxy(for: work), .off)

        XCTAssertFalse(ProfileProxy(kind: .http, host: "http://proxy.example", port: 8080).isValid, "no scheme")
        XCTAssertFalse(ProfileProxy(kind: .http, host: "proxy example", port: 8080).isValid, "no spaces")
        XCTAssertFalse(ProfileProxy(kind: .socks5, host: "127.0.0.1", port: 0).isValid)
        XCTAssertFalse(ProfileProxy(kind: .socks5, host: "127.0.0.1", port: 70_000).isValid)
        store.set(ProfileProxy(kind: .socks5, host: "", port: 1080), for: work)
        XCTAssertEqual(store.proxy(for: work), .off, "an invalid proxy isn't saved")

        let socks = ProfileProxy(kind: .socks5, host: "127.0.0.1", port: 1080, bypass: ["localhost", " "])
        store.set(socks, for: work)
        XCTAssertEqual(store.proxy(for: work), socks)
        XCTAssertEqual(ProfileProxyStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))).proxy(for: work), socks,
                       "saved on this Mac")
        XCTAssertEqual(store.proxy(for: personal), .off, "other profiles connect directly")

        let workStore = WKWebsiteDataStore.nonPersistent()
        store.apply(to: workStore, profileID: work)
        XCTAssertEqual(workStore.proxyConfigurations.count, 1)
        let http = ProfileProxy(kind: .http, host: "proxy.example", port: 3128)
        store.set(http, for: work)
        store.apply(to: workStore, profileID: work)
        XCTAssertEqual(workStore.proxyConfigurations.count, 1)
        let personalStore = WKWebsiteDataStore.nonPersistent()
        store.apply(to: personalStore, profileID: personal)
        XCTAssertTrue(personalStore.proxyConfigurations.isEmpty)

        store.set(.off, for: work)
        store.apply(to: workStore, profileID: work)
        XCTAssertTrue(workStore.proxyConfigurations.isEmpty, "Off returns to a direct connection")
    }

    /// Traffic really goes through the proxy: a loopback listener stands in for an HTTP
    /// proxy and sees WebKit's CONNECT for an https page; a bypassed host never reaches it.
    /// Then a profile store that carries a proxy can still be removed.
    func testTrafficGoesThroughTheProxyAndBypassedHostsDont() async throws {
        let seen = ProxyLines()
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                if let data, let text = String(data: data, encoding: .utf8) { seen.add(text.components(separatedBy: "\r\n").first ?? "") }
                connection.cancel()
            }
        }
        let ready = expectation(description: "listener ready")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.start(queue: .main)
        await fulfillment(of: [ready], timeout: 5)
        defer { listener.cancel() }
        let port = try XCTUnwrap(listener.port?.rawValue)

        let proxy = ProfileProxy(kind: .http, host: "127.0.0.1", port: Int(port), bypass: ["bypass.invalid"])
        let dataStore = WKWebsiteDataStore.nonPersistent()
        dataStore.proxyConfigurations = proxy.configurations
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        webView.load(URLRequest(url: try XCTUnwrap(URL(string: "https://through.invalid/"))))
        for _ in 0..<150 where !seen.contains("CONNECT through.invalid:443") { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(seen.contains("CONNECT through.invalid:443"), "the page went through the proxy: \(seen.lines)")
        webView.load(URLRequest(url: try XCTUnwrap(URL(string: "https://bypass.invalid/"))))
        try await Task.sleep(for: .seconds(2))
        XCTAssertFalse(seen.contains("bypass.invalid"), "a bypassed host connects directly: \(seen.lines)")
        webView.stopLoading()

        // The store a profile gets from Rain carries its saved proxy (the app's store), and a
        // profile without one gets a store left alone.
        let hooked = UUID()
        ProfileProxyStore.shared.set(proxy, for: hooked)
        XCTAssertEqual(ProfileDataStores.websiteDataStore(for: hooked).proxyConfigurations.count, 1)
        try await ProfileDataStores.removeWebsiteDataStore(for: hooked)
        XCTAssertEqual(ProfileProxyStore.shared.proxy(for: hooked), .off, "removal cleared it")

        // A profile whose store has a proxy can still be deleted (its store removed).
        suite = "rain.proxy.tests.\(UUID().uuidString)"
        let profile = UUID()
        let saved = ProfileProxyStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        saved.set(proxy, for: profile)
        var store: WKWebsiteDataStore? = WKWebsiteDataStore(forIdentifier: profile)
        // Session ▸ Proxy… sets it through a new object for the profile's store, while a tab's
        // web view (and dark mode's guard on its own style sheet fetch, mac-dark-ink) reads it
        // from the one it was made with: that one must see the proxy too.
        saved.apply(to: WKWebsiteDataStore(forIdentifier: profile), profileID: profile)
        XCTAssertEqual(store?.proxyConfigurations.count, 1)
        store = nil
        // Deleting the profile clears its proxy first: a proxied store stays in use by the
        // network process until its proxy is gone.
        try await ProfileDataStores.removeWebsiteDataStore(for: profile, proxies: saved)
        XCTAssertEqual(saved.proxy(for: profile), .off)
    }
}

/// Request lines the stand-in proxy received.
private final class ProxyLines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var lines: [String] { lock.withLock { stored } }
    func add(_ line: String) { lock.withLock { stored.append(line) } }
    func contains(_ part: String) -> Bool { lines.contains { $0.contains(part) } }
}
