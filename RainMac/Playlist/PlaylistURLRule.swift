// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Absolute http(s) URL with a host, no user or password, at most 8 KiB.
/// Add and recovery both refuse anything else before a probe or a write.
enum PlaylistURLRule {
    static let maxUTF8Bytes = 8 * 1024

    static func accepts(_ url: URL) -> Bool {
        let absolute = url.absoluteString
        guard absolute.utf8.count <= maxUTF8Bytes else { return false }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let scheme = components.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return false }
        guard let host = components.host, !host.isEmpty else { return false }
        if components.user != nil || components.password != nil { return false }
        if url.user != nil || url.password != nil { return false }
        return true
    }
}
