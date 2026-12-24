// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Foundation
import Observation

enum PlaylistItemRowState: Equatable, Sendable {
    case ready
    case needsSourcePage
}

enum PlaylistItemDisplay {
    static let needsSourcePage = "This item can't be played here."
    static let openSourcePage = "Open Source Page"

    static func rowState(for item: PlaylistItem) -> PlaylistItemRowState {
        if item.storageState == .invalid || item.streamURL == nil {
            return .needsSourcePage
        }
        return .ready
    }

    static func subtitle(for item: PlaylistItem) -> String {
        let trimmed = item.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return AddressResolver.hostForDisplay(item.pageURL ?? item.streamURL)
    }

    static func durationText(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// Fraction of the item already played. Nil when there is nothing to draw.
    static func resumeFraction(for item: PlaylistItem) -> Double? {
        guard let duration = item.duration, duration > 0, item.lastPosition > 0 else { return nil }
        return min(1, item.lastPosition / duration)
    }
}

/// Reduce Motion for Playlist chrome. Video playback itself is not UI motion.
@MainActor
@Observable
final class PlaylistMotion {
    private(set) var reduce: Bool

    @ObservationIgnored private var token: NSObjectProtocol?

    init() {
        reduce = Motion.reduceMotion
        token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reduce = Motion.reduceMotion
            }
        }
    }

    deinit {
        if let token {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }
}
