// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// One Playlist row prepared for the native player.
struct PlaybackItem: Equatable, Sendable {
    var url: URL
    var title: String
    var artworkURL: URL?
    var isLocal: Bool
    var playlistItemID: UUID
    var pageURL: URL?
    var resumePosition: Double
}

enum PlaybackSleep: Equatable, Hashable, Sendable {
    case off
    case minutes(Int)
    case endOfItem
}
