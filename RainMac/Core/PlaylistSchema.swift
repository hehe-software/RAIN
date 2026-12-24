// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Identifiers the playlist migration seeds. `PlaylistStore` writes the rows.
/// The folder id and title match iOS `PlaylistFolder` at 5ff28c5.
enum PlaylistSchema {
    static let defaultFolderID = UUID(uuidString: "00000000-0000-0000-0000-0000000A1A7E")!
    static let defaultFolderTitle = "Playlist"
}
