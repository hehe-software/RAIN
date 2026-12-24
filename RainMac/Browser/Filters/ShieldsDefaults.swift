// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//  Global Shields defaults in UserDefaults. Per-site rows override these.
//  Settings UI is brief 08.
//

import Foundation

nonisolated enum ShieldsDefaults {
    private static let adsLevelKey = "browser_shields_ads_level"
    private static let fingerprintingKey = "browser_shields_fingerprinting"
    private static let cookiesKey = "browser_shields_cookies"
    private static let blockScriptsKey = "browser_shields_block_scripts"
    private static let httpsUpgradeKey = "browser_shields_https_upgrade"
    static let shieldsEnabledKey = "browser_shields_enabled"

    static var adsLevel: SiteShieldSettings.AdsLevel {
        get {
            SiteShieldSettings.AdsLevel(rawValue: TestHostIsolation.defaults.string(forKey: adsLevelKey) ?? "")
                ?? .aggressive
        }
        set { TestHostIsolation.defaults.set(newValue.rawValue, forKey: adsLevelKey) }
    }

    static var fingerprinting: SiteShieldSettings.Fingerprinting {
        get {
            SiteShieldSettings.Fingerprinting(rawValue: TestHostIsolation.defaults.string(forKey: fingerprintingKey) ?? "")
                ?? .standard
        }
        set { TestHostIsolation.defaults.set(newValue.rawValue, forKey: fingerprintingKey) }
    }

    static var cookies: SiteShieldSettings.CookieMode {
        get {
            SiteShieldSettings.CookieMode(rawValue: TestHostIsolation.defaults.string(forKey: cookiesKey) ?? "")
                ?? .thirdParty
        }
        set { TestHostIsolation.defaults.set(newValue.rawValue, forKey: cookiesKey) }
    }

    static var blockScripts: Bool {
        get { TestHostIsolation.defaults.object(forKey: blockScriptsKey) as? Bool ?? false }
        set { TestHostIsolation.defaults.set(newValue, forKey: blockScriptsKey) }
    }

    static var httpsUpgrade: Bool {
        get { TestHostIsolation.defaults.object(forKey: httpsUpgradeKey) as? Bool ?? true }
        set { TestHostIsolation.defaults.set(newValue, forKey: httpsUpgradeKey) }
    }

    /// Used when a site has no stored Shields row. On until the user turns it off.
    static var shieldsEnabled: Bool {
        get { TestHostIsolation.defaults.object(forKey: shieldsEnabledKey) as? Bool ?? true }
        set { TestHostIsolation.defaults.set(newValue, forKey: shieldsEnabledKey) }
    }
}

nonisolated enum BrowserStats {
    private static let totalKey = "browser_stats_total_blocked"
    #if DEBUG
    /// Test seam. Receives the contributing runtime's identity on every
    /// accepted increment, so a test can attribute global-count changes to a
    /// specific runtime. Nil outside tests; compiled out of Release.
    static var onIncrementForTesting: ((ObjectIdentifier) -> Void)?
    #endif

    static var totalBlocked: Int {
        get { TestHostIsolation.defaults.integer(forKey: totalKey) }
        set { TestHostIsolation.defaults.set(newValue, forKey: totalKey) }
    }

    static var estimatedTimeSaved: TimeInterval {
        Double(totalBlocked) * 0.050
    }

    static func add(_ count: Int, from contributor: AnyObject? = nil) {
        guard let count = ShieldArithmetic.acceptedDelta(count) else { return }
        totalBlocked = ShieldArithmetic.saturatingAdd(totalBlocked, count)
        #if DEBUG
        if let contributor {
            onIncrementForTesting?(ObjectIdentifier(contributor))
        }
        #endif
    }

}
