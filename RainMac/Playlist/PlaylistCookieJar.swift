// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import WebKit

/// Cookies for one probe, taken from that origin profile's `WKHTTPCookieStore`.
/// A missing profile yields no header. Process-default cookies are never read.
@MainActor
enum PlaylistCookieJar {
    // AVFoundation only stays off the shared cookie jar when this option holds
    // at least one cookie (observed on macOS 26; guarded by regression tests).
    nonisolated static func isolatedAssetCookies(_ origin: [HTTPCookie]) -> [HTTPCookie] {
        origin + [inertAssetCookie]
    }

    private nonisolated static var inertAssetCookie: HTTPCookie {
        HTTPCookie(properties: [
            .name: "rain_isolation",
            .value: "1",
            .domain: "rain-isolation.invalid",
            .path: "/",
            .version: 0
        ])!
    }

    static func header(for url: URL, profileID: UUID?) async -> String? {
        let matching = await cookies(for: url, profileID: profileID)
        guard !matching.isEmpty else { return nil }
        return HTTPCookie.requestHeaderFields(with: matching)["Cookie"]
    }

    static func header(for url: URL, in store: WKWebsiteDataStore) async -> String? {
        let matching = await cookies(for: url, in: store)
        guard !matching.isEmpty else { return nil }
        return HTTPCookie.requestHeaderFields(with: matching)["Cookie"]
    }

    /// Origin cookies for `AVURLAssetHTTPCookiesKey`. Empty when the profile is missing.
    static func cookies(for url: URL, profileID: UUID?) async -> [HTTPCookie] {
        guard let profileID, PlaylistOriginStore.profileExists(profileID) else { return [] }
        return await cookies(for: url, in: ProfileDataStores.websiteDataStore(for: profileID))
    }

    static func cookies(for url: URL, in store: WKWebsiteDataStore) async -> [HTTPCookie] {
        let cookies = await allCookies(in: store.httpCookieStore)
        return cookies.filter { matches($0, url: url) }
    }

    private static func allCookies(in store: WKHTTPCookieStore) async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            store.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    private static func matches(_ cookie: HTTPCookie, url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        let domain = cookie.domain.lowercased()
        let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
        let hostMatch = host == bare || (domain.hasPrefix(".") && host.hasSuffix(domain))
        guard hostMatch else { return false }
        if cookie.isSecure, url.scheme?.lowercased() != "https" { return false }
        // `url.path` decodes `%2F` into a slash and widens the cookie path.
        let encoded = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        let path = encoded.isEmpty ? "/" : encoded
        let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
        return pathMatches(cookiePath: cookiePath, requestPath: path)
    }

    /// RFC 6265 §5.1.4. Equal paths match. A prefix matches only when the cookie
    /// path ends in `/`, or the next request-path character is `/`.
    static func pathMatches(cookiePath: String, requestPath: String) -> Bool {
        if requestPath == cookiePath { return true }
        guard requestPath.hasPrefix(cookiePath), cookiePath.count < requestPath.count else { return false }
        if cookiePath.hasSuffix("/") { return true }
        let boundary = requestPath.index(requestPath.startIndex, offsetBy: cookiePath.count)
        return requestPath[boundary] == "/"
    }
}
