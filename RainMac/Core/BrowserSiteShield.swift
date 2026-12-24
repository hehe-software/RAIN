// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Per-(profile, host) Shields row. The host is stored as given; registrable-domain folding is the store's.
/// Personal's rows persist in the legacy host-keyed `browserSiteShield` — pre-v5 builds on
/// this container still read and write them — and every other profile persists in
/// `browserSiteShieldProfile`, so `profileID` is routing metadata, not a legacy column.
nonisolated struct BrowserSiteShield: Equatable, Sendable {
    enum AdsLevel: String, Sendable {
        case standard
        case aggressive
    }

    enum Fingerprinting: String, Sendable {
        case off
        case standard
    }

    enum CookieMode: String, Sendable {
        case thirdParty
        case all
    }

    /// The profile this exception belongs to. Defaults to Personal, which is also what migrated rows hold.
    var profileID: UUID = BrowserProfile.personalID
    var host: String
    var shieldsEnabled: Bool
    var adsLevel: AdsLevel
    var blockScripts: Bool
    var fingerprinting: Fingerprinting
    var cookies: CookieMode
    var updated: Date
}
