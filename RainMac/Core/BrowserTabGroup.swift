// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Named tab group inside a profile. Open tabs themselves stay in the session JSON.
/// Adapted from iOS `BrowserTabGroup` at 5ff28c5.
nonisolated struct BrowserTabGroup: Identifiable, Equatable, Sendable {
    let id: UUID
    let profileID: UUID
    var name: String
    var selectedTabID: UUID?
}

/// User-facing text for a refused space name.
nonisolated enum TabGroupError: Error, Equatable, LocalizedError, Sendable {
    case invalidName
    case duplicateName

    var errorDescription: String? {
        switch self {
        case .invalidName: "Enter a name with up to 60 characters."
        case .duplicateName: "A session with this name already exists."
        }
    }
}

/// Mac-only look of a space. iOS tab groups have no symbol or color, and this table is not synced.
nonisolated struct SpaceAppearance: Equatable, Sendable {
    var groupID: UUID
    var symbol: String
    var color: String
}
