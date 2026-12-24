// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Per-site page zoom, stored as a percent. The key matches iOS `BrowserPageTextSize`
/// at 5ff28c5: one value per profile and host. A missing value is 100.
nonisolated enum BrowserPageTextSize {
    static let minimum = 50
    static let maximum = 300
    static let step = 10
    static let standard = 100

    static func clamp(_ value: Int) -> Int {
        min(max(value, minimum), maximum)
    }

    static func zoom(for percent: Int) -> Double {
        Double(clamp(percent)) / 100
    }

    static func key(profileID: UUID, host: String) -> String {
        "browser_text_size_\(profileID.uuidString)_\(host.lowercased())"
    }

    static func load(profileID: UUID, host: String, defaults: UserDefaults = TestHostIsolation.defaults) -> Int {
        let value = defaults.integer(forKey: key(profileID: profileID, host: host))
        return value == 0 ? standard : clamp(value)
    }

    static func save(_ value: Int, profileID: UUID, host: String, defaults: UserDefaults = TestHostIsolation.defaults) {
        defaults.set(clamp(value), forKey: key(profileID: profileID, host: host))
    }

    /// Stored percent for this host, or 100 when the URL has no host.
    static func displayPercent(url: URL?, profileID: UUID, defaults: UserDefaults = TestHostIsolation.defaults) -> Int {
        guard let host = url?.host, !host.isEmpty else { return standard }
        return load(profileID: profileID, host: host, defaults: defaults)
    }
}
