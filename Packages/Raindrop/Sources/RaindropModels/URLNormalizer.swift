// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Dedupe key from contract §3.
///
/// Lowercases the scheme and host, drops the default port (80 for http, 443 for https)
/// and the fragment, and keeps the path, query, and trailing slash as written.
/// Userinfo is kept as written: §3 does not say to drop it. Percent-encoding in the
/// path, query, and userinfo is not decoded and its hex case is not changed.
public enum URLNormalizer {
    public static func dedupeKey(_ url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawScheme = components.scheme,
              !rawScheme.isEmpty
        else {
            return stripFragment(url.absoluteString)
        }

        let scheme = rawScheme.lowercased()
        guard var host = components.host, !host.isEmpty else {
            return stripFragment(url.absoluteString)
        }
        host = host.lowercased()
        if host.contains(":"), !host.hasPrefix("[") {
            host = "[\(host)]"
        }

        var key = "\(scheme)://"
        if let user = components.percentEncodedUser {
            key += user
            if let password = components.percentEncodedPassword {
                key += ":"
                key += password
            }
            key += "@"
        }
        key += host
        if let port = components.port, !isDefaultPort(port, scheme: scheme) {
            key += ":\(port)"
        }
        key += components.percentEncodedPath
        if let query = components.percentEncodedQuery {
            key += "?"
            key += query
        }
        return key
    }

    private static func isDefaultPort(_ port: Int, scheme: String) -> Bool {
        (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
    }

    private static func stripFragment(_ value: String) -> String {
        guard let hash = value.firstIndex(of: "#") else { return value }
        return String(value[..<hash])
    }
}
