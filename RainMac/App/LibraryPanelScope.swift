// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// What one window's History, Bookmarks, or Reading List is allowed to show.
/// A private browser window is its own scope: no rows and no mutations.
enum LibraryPanelScope: Equatable {
    case profile(UUID)
    case privateWindow

    /// Ephemeral spaces have no profile. Those windows are private.
    static func of(spaceKey: SpaceKey?) -> LibraryPanelScope {
        guard let profileID = spaceKey?.profileID else { return .privateWindow }
        return .profile(profileID)
    }

}
