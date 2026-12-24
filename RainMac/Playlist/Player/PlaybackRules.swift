// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AVFoundation

struct PlaybackRateAssignment: Equatable, Sendable {
    /// Value to write to `defaultRate`, or nil when it already matches.
    var defaultRate: Float?
    /// Value to write to `rate`, or nil when the player is not playing or the rate already matches.
    var rate: Float?
}

/// `defaultRate` changes only when it differs. `rate` changes only while
/// playing and only when it differs. Writing either value re-enters the
/// time-control observer. On iOS an unguarded write looped at about 700 Hz.
func playbackRateAssignment(
    requested: Float,
    defaultRate: Float,
    rate: Float,
    timeControlStatus: AVPlayer.TimeControlStatus
) -> PlaybackRateAssignment {
    PlaybackRateAssignment(
        defaultRate: defaultRate != requested ? requested : nil,
        rate: timeControlStatus == .playing && rate != requested ? requested : nil
    )
}
