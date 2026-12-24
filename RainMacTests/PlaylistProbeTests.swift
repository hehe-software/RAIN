// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit
import XCTest
@testable import RainMac

@MainActor
final class PlaylistProbeTests: XCTestCase {
    private var processCookie: HTTPCookie?

    override func tearDown() async throws {
        if let processCookie {
            HTTPCookieStorage.shared.deleteCookie(processCookie)
        }
        processCookie = nil
    }

    func testProbeSendsOnlyTheOriginProfilesCookies() async throws {
        executionTimeAllowance = 30
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        let media = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/media/cookie.mp4"))
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/watch"))
        server.serveMedia(path: "/media/cookie.mp4", bytes: 32)
        let process = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "127.0.0.1",
            .path: "/",
            .name: "rain_process",
            .value: "shared",
        ]))
        processCookie = process
        HTTPCookieStorage.shared.setCookie(process)

        let alphaStore = WKWebsiteDataStore.nonPersistent()
        let betaStore = WKWebsiteDataStore.nonPersistent()
        try await setCookie(name: "rain_profile", value: "alpha", in: alphaStore)
        try await setCookie(name: "rain_profile", value: "beta", in: betaStore)
        let alphaHeader = await PlaylistCookieJar.header(for: media, in: alphaStore)
        let betaHeader = await PlaylistCookieJar.header(for: media, in: betaStore)
        let alpha = try XCTUnwrap(alphaHeader)
        let beta = try XCTUnwrap(betaHeader)
        XCTAssertTrue(alpha.contains("rain_profile=alpha"))
        XCTAssertFalse(alpha.contains("beta"))
        XCTAssertFalse(alpha.contains("rain_process"))
        XCTAssertTrue(beta.contains("rain_profile=beta"))
        XCTAssertFalse(beta.contains("alpha"))
        XCTAssertFalse(beta.contains("rain_process"))

        let probe = PlaylistProbe(timeout: 3)
        _ = await probe.isPlayable(media, pageURL: page, cookieHeader: alpha)
        _ = await probe.isPlayable(media, pageURL: page, cookieHeader: beta)
        let hits = server.recordedHits().filter { $0.path == "/media/cookie.mp4" }
        let heads = hits.filter { $0.method == "HEAD" }
        let gets = hits.filter { $0.method == "GET" }
        XCTAssertFalse(heads.isEmpty)
        XCTAssertTrue(heads.allSatisfy { $0.cookie == nil })
        XCTAssertGreaterThanOrEqual(gets.count, 2)
        XCTAssertTrue(gets.contains { $0.cookie?.contains("rain_profile=alpha") == true && $0.cookie?.contains("beta") != true })
        XCTAssertTrue(gets.contains { $0.cookie?.contains("rain_profile=beta") == true && $0.cookie?.contains("alpha") != true })
        XCTAssertTrue(hits.allSatisfy { $0.cookie?.contains("rain_process") != true })
    }

    func testProbeStopsAfterABoundedBodyWhenRangeIsIgnored() async throws {
        executionTimeAllowance = 20
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        let size = 4 * 1024 * 1024
        server.serveUnbounded(path: "/huge.mp4", bytes: size, type: "video/mp4")
        let media = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/huge.mp4"))
        let probe = PlaylistProbe(timeout: 3)
        _ = await probe.isPlayable(media, pageURL: URL(string: "http://127.0.0.1/watch"), cookieHeader: nil)
        let written = server.bytesWritten(for: "/huge.mp4")
        XCTAssertGreaterThan(written, 0)
        XCTAssertLessThan(written, size / 2)
    }

    func testCookiePathMatchesOnlyOnASlashBoundary() async throws {
        XCTAssertTrue(PlaylistCookieJar.pathMatches(cookiePath: "/account", requestPath: "/account"))
        XCTAssertTrue(PlaylistCookieJar.pathMatches(cookiePath: "/account", requestPath: "/account/x"))
        XCTAssertFalse(PlaylistCookieJar.pathMatches(cookiePath: "/account", requestPath: "/accounting/x"))
        XCTAssertFalse(PlaylistCookieJar.pathMatches(cookiePath: "/account", requestPath: "/accounting/clip.mp4"))
        XCTAssertTrue(PlaylistCookieJar.pathMatches(cookiePath: "/account/", requestPath: "/account/x"))
        XCTAssertFalse(PlaylistCookieJar.pathMatches(cookiePath: "/account/", requestPath: "/account"))
        XCTAssertTrue(PlaylistCookieJar.pathMatches(cookiePath: "/", requestPath: "/account"))
        XCTAssertTrue(PlaylistCookieJar.pathMatches(cookiePath: "/", requestPath: "/accounting/clip.mp4"))

        let store = WKWebsiteDataStore.nonPersistent()
        try await setCookie(name: "acct", value: "1", path: "/account", in: store)
        try await setCookie(name: "dir", value: "1", path: "/account/", in: store)
        try await setCookie(name: "root", value: "1", path: "/", in: store)

        let exactHeader = await header("/account", store: store)
        let exact = try XCTUnwrap(exactHeader)
        XCTAssertTrue(exact.contains("acct=1"))
        XCTAssertFalse(exact.contains("dir="))
        XCTAssertTrue(exact.contains("root=1"))

        let childHeader = await header("/account/x", store: store)
        let child = try XCTUnwrap(childHeader)
        XCTAssertTrue(child.contains("acct=1"))
        XCTAssertTrue(child.contains("dir=1"))
        XCTAssertTrue(child.contains("root=1"))

        let siblingHeader = await header("/accounting/clip.mp4", store: store)
        let sibling = try XCTUnwrap(siblingHeader)
        XCTAssertFalse(sibling.contains("acct="))
        XCTAssertFalse(sibling.contains("dir="))
        XCTAssertTrue(sibling.contains("root=1"))
    }

    func testEncodedSlashDoesNotWidenCookiePath() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        try await setCookie(name: "acct", value: "1", path: "/account", domain: "h", in: store)
        try await setCookie(name: "dir", value: "1", path: "/account/", domain: "h", in: store)

        let encoded = try XCTUnwrap(URL(string: "https://h/account%2Fx/clip.mp4"))
        let encodedHeader = await PlaylistCookieJar.header(for: encoded, in: store)
        XCTAssertNil(encodedHeader)

        let plain = try XCTUnwrap(URL(string: "https://h/account/x/clip.mp4"))
        let plainHeader = await PlaylistCookieJar.header(for: plain, in: store)
        let both = try XCTUnwrap(plainHeader)
        XCTAssertTrue(both.contains("acct=1"))
        XCTAssertTrue(both.contains("dir=1"))
    }

    private func header(_ path: String, store: WKWebsiteDataStore) async -> String? {
        await PlaylistCookieJar.header(for: URL(string: "http://127.0.0.1\(path)")!, in: store)
    }

    private func setCookie(name: String, value: String, in store: WKWebsiteDataStore) async throws {
        try await setCookie(name: name, value: value, path: "/", in: store)
    }

    private func setCookie(
        name: String,
        value: String,
        path: String,
        domain: String = "127.0.0.1",
        in store: WKWebsiteDataStore
    ) async throws {
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: domain,
            .path: path,
            .name: name,
            .value: value,
        ]))
        await withCheckedContinuation { continuation in
            store.httpCookieStore.setCookie(cookie) {
                continuation.resume()
            }
        }
    }
}
