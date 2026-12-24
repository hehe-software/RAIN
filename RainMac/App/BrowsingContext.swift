// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit

enum BrowsingMode: Sendable {
    case normal
    case privateBrowsing
}

/// One browsing mode and profile, and the website data store every tab in that epoch shares.
/// The store is chosen once and never replaced on this instance.
///
/// Normal mode takes the store from `ProfileDataStores`: Personal stays on the default
/// store (keeping the 2026-09 beta's logins), other profiles use
/// `WKWebsiteDataStore(forIdentifier:)`. Private mode ignores `profileID` and shares one
/// nonpersistent store per epoch, as before. `init(mode:)` defaults to Personal.
@MainActor
final class BrowsingContext {
    let mode: BrowsingMode
    let profileID: UUID
    let websiteDataStore: WKWebsiteDataStore

    init(mode: BrowsingMode, profileID: UUID = BrowserProfile.personalID) {
        self.mode = mode
        self.profileID = profileID
        switch mode {
        case .normal:
            self.websiteDataStore = ProfileDataStores.websiteDataStore(for: profileID)
        case .privateBrowsing:
            self.websiteDataStore = .nonPersistent()
        }
    }
}
