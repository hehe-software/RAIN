// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

nonisolated struct SiteShieldSettings: Equatable, Sendable {
    enum AdsLevel: String, Sendable, Codable {
        case standard
        case aggressive
    }

    enum Fingerprinting: String, Sendable, Codable {
        case off
        case standard
    }

    enum CookieMode: String, Sendable, Codable {
        case thirdParty
        case all
    }

    var host: String
    var shieldsEnabled: Bool
    var adsLevel: AdsLevel
    var blockScripts: Bool
    var fingerprinting: Fingerprinting
    var cookies: CookieMode
    var updated: Date

    static func defaults(for host: String) -> SiteShieldSettings {
        let registrable = PublicSuffix.registrableDomain(host: host)
        return SiteShieldSettings(
            host: registrable.isEmpty ? host : registrable,
            shieldsEnabled: ShieldsDefaults.shieldsEnabled,
            adsLevel: ShieldsDefaults.adsLevel,
            blockScripts: ShieldsDefaults.blockScripts,
            fingerprinting: ShieldsDefaults.fingerprinting,
            cookies: ShieldsDefaults.cookies,
            updated: Date()
        )
    }

    /// Copy the current global Advanced fallback (ads, scripts, fingerprinting, cookies).
    mutating func applyGlobalDefaults() {
        adsLevel = ShieldsDefaults.adsLevel
        blockScripts = ShieldsDefaults.blockScripts
        fingerprinting = ShieldsDefaults.fingerprinting
        cookies = ShieldsDefaults.cookies
    }

    static func resolved(
        for url: URL,
        store: any SiteShieldSettingsStore,
        profileID: UUID = BrowserProfile.personalID
    ) -> SiteShieldSettings {
        let host = PublicSuffix.registrableDomain(for: url)
        let key = host.isEmpty ? (url.host() ?? url.host ?? "") : host
        return store.siteShield(for: key, profileID: profileID) ?? .defaults(for: key)
    }
}

/// Per-site Shields keyed by (profile, registrable domain).
protocol SiteShieldSettingsStore: AnyObject {
    func siteShield(for host: String, profileID: UUID) -> SiteShieldSettings?
    func setSiteShield(_ settings: SiteShieldSettings, for host: String, profileID: UUID)
}

/// Empty stand-in. The app installs the library store after the database opens.
/// Tests keep this store unless they install another.
final class MemorySiteShieldSettingsStore: SiteShieldSettingsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: SiteShieldSettings] = [:]

    func siteShield(for host: String, profileID: UUID) -> SiteShieldSettings? {
        let key = self.key(host, profileID: profileID)
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }

    func setSiteShield(_ settings: SiteShieldSettings, for host: String, profileID: UUID) {
        var stored = settings
        stored.host = registrable(host)
        lock.lock()
        values[key(host, profileID: profileID)] = stored
        lock.unlock()
    }

    /// The profile id makes one profile's exception invisible to another's.
    private func key(_ host: String, profileID: UUID) -> String {
        "\(profileID.uuidString.lowercased())\u{1}\(registrable(host))"
    }

    private func registrable(_ host: String) -> String {
        let domain = PublicSuffix.registrableDomain(host: host)
        return domain.isEmpty ? host : domain
    }
}
