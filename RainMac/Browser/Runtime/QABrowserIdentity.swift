// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import WebKit

#if DEBUG
enum QABrowserIdentity {
    private static let qaBundleID = "hehe.software.rain.mac.qa"
    private static let suffixKey = "RainQAUserAgentSuffix"
    private static let maxUTF8Bytes = 160

    static func apply(to configuration: WKWebViewConfiguration) {
        guard Bundle.main.bundleIdentifier == qaBundleID else { return }
        guard let suffix = Bundle.main.object(forInfoDictionaryKey: suffixKey) as? String else { return }
        guard accepts(suffix) else { return }
        configuration.applicationNameForUserAgent = suffix
    }

    private static func accepts(_ suffix: String) -> Bool {
        let bytes = Array(suffix.utf8)
        guard !bytes.isEmpty, bytes.count <= maxUTF8Bytes else { return false }
        var hasNonSpace = false
        for byte in bytes {
            guard byte >= 0x20, byte <= 0x7e else { return false }
            if byte != 0x20 { hasNonSpace = true }
        }
        return hasNonSpace
    }
}
#endif
