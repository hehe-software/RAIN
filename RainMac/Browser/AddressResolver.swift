// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//
//  AddressResolver.swift
//  Rain
//

import Foundation
import Network

enum AddressResolver {
    static func resolve(_ input: String, engine: SearchEngine) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           url.host() != nil || url.host != nil {
            return url
        }

        let hasWhitespace = trimmed.contains(where: \.isWhitespace)
        if !hasWhitespace, isLikelyLocation(trimmed), let url = schemeless(trimmed) {
            return url
        }

        return engine.queryURL(trimmed)
    }

    /// A website address only (`mac-site-shortcuts` D1): `resolve` without the search fallback.
    /// An `http(s)` URL with a host, or a bare host, IP or `localhost` given a scheme by
    /// `schemeless`; nil for a search phrase, another scheme, or an address carrying a user
    /// name or password.
    static func location(_ input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        var url: URL?
        if let parsed = URL(string: trimmed), let scheme = parsed.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            url = parsed
        } else if !trimmed.contains("://"), isLikelyLocation(trimmed) {
            url = schemeless(trimmed)
        }
        guard let url, let host = url.host(), !host.isEmpty, !host.hasPrefix("."), !host.hasSuffix("."),
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    /// Host shown as a tab title, without a leading `www.`.
    static func hostForDisplay(_ url: URL?) -> String {
        guard var host = url?.host(), !host.isEmpty else { return "" }
        if host.lowercased().hasPrefix("www.") {
            host.removeFirst(4)
        }
        return host
    }

    /// A typed address without a scheme (mac-certificate-warnings): `http://` for hosts that
    /// can't have a publicly trusted certificate and usually serve plain http (`localhost`,
    /// `.localhost`, IP addresses), `https://` for every other host. `.local` keeps https:
    /// company networks name https servers that way.
    static func schemeless(_ input: String) -> URL? {
        guard let secure = URL(string: "https://\(input)") else { return nil }
        guard let host = secure.host()?.lowercased() else { return secure }
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        let local = bare == "localhost" || bare.hasSuffix(".localhost")
            || IPv4Address(bare) != nil || IPv6Address(bare) != nil
        return local ? URL(string: "http://\(input)") : secure
    }

    /// Bare host / IP / localhost, optionally with `:port` and `/path`.
    private static func isLikelyLocation(_ input: String) -> Bool {
        if input.contains(".") { return true }
        if input.hasPrefix("["), let close = input.firstIndex(of: "]") {
            return IPv6Address(String(input[input.index(after: input.startIndex)..<close])) != nil
        }

        let hostAndPort = input.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? input
        let host = hostAndPort.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? hostAndPort
        return host.caseInsensitiveCompare("localhost") == .orderedSame
    }
}
