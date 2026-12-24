// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Haptic ticks on the trackpad at a gesture's decision points (mac-trackpad-feedback).
/// The system's trackpad setting decides whether a tick is felt; mice ignore it.
@MainActor
enum TrackpadFeedback {
    enum Cue: Equatable {
        /// A gesture crossed the point where letting go changes the outcome.
        case threshold
        /// Something snapped into place, or a target side changed.
        case alignment

        var pattern: NSHapticFeedbackManager.FeedbackPattern {
            switch self {
            case .threshold: .levelChange
            case .alignment: .alignment
            }
        }
    }

    /// Tests replace this to record cues instead of playing them.
    static var performer: (Cue) -> Void = { cue in
        NSHapticFeedbackManager.defaultPerformer.perform(cue.pattern, performanceTime: .now)
    }

    static func play(_ cue: Cue) { performer(cue) }
}

/// The one firing rule: a tick when a live gesture moves into another region, never for
/// its first sample and never twice in a row for the same region. Callers reset it when the
/// gesture ends and never feed it momentum samples.
struct FeedbackRegion<Region: Equatable> {
    private var current: Region?
    private var started = false

    /// True when this sample changed region after the gesture's first sample.
    mutating func update(_ region: Region) -> Bool {
        defer { current = region; started = true }
        return started && current != region
    }

    mutating func reset() {
        current = nil
        started = false
    }
}
