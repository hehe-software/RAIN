// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// A browsing profile. Personal keeps the default website data store.
/// Adapted from iOS `BrowserProfile` at 5ff28c5. The website data store lives in
/// `ProfileDataStores` so this value stays free of WebKit.
nonisolated struct BrowserProfile: Identifiable, Equatable, Sendable {
    /// Same id iOS seeds for Personal.
    static let personalID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    let id: UUID
    var name: String
    var symbol: String = "person.fill"
    var color: String = "blue"
    var selectedTabID: UUID?
    var selectedGroupID: UUID?
    /// iOS sets this once a profile has had a tab session. Mac has no `browserTab`
    /// table, so migration leaves it false until a later session slice.
    var hasTabSession: Bool = false
}
