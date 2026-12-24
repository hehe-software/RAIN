// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

enum InstanceGuard {
    static func isNativeMacRain(_ app: NSRunningApplication) -> Bool {
        isNativeMacRain(bundleURL: app.bundleURL, executableURL: app.executableURL)
    }

    /// Launch Services may report the iPad wrapper with the same bundle ID.
    /// Require positive native-platform evidence before handing off and quitting.
    static func isNativeMacRain(bundleURL: URL?, executableURL: URL?) -> Bool {
        guard let bundleURL, let executableURL,
              !executableURL.pathComponents.contains("Wrapper"),
              let info = Bundle(url: bundleURL)?.infoDictionary, !info.isEmpty,
              info["LSRequiresIPhoneOS"] == nil else { return false }
        let platforms = info["CFBundleSupportedPlatforms"] as? [String] ?? []
        return platforms.contains("MacOSX") || info["DTPlatformName"] as? String == "macosx"
    }
}
