// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

/// One row in a space or in a profile's essentials grid: a `BrowserSession` plus pin state.
@MainActor
@Observable
final class BrowserTab: Identifiable {
    /// Equal to `session.id`, including across a cross-profile move.
    nonisolated let id: UUID

    let session: BrowserSession

    /// The address a pinned tab or an essential returns to. nil means a normal tab.
    private(set) var pinnedURL: URL?

    /// Whether a runtime (web view) exists right now.
    var isLoaded: Bool { session.runtime != nil }

    /// True after Close or reset unloaded the tab back to its pinned address, and until a
    /// replacement navigation commits: the row shows `pinnedURL` and activation, unpinning
    /// and cross-profile moves resume the pinned address, never the browsed-away one.
    /// Derived: `unloadToPinnedAddress()` discards the browsed address, so a pinned row
    /// whose session holds no committed URL has returned to its pin. A replaced navigation
    /// commits a URL (even the same one — the address is nil in between), ending the state.
    var showsPinnedAddress: Bool {
        pinnedURL != nil && session.committedURL == nil
    }

    init(session: BrowserSession, pinnedURL: URL? = nil) {
        self.id = session.id
        self.session = session
        self.pinnedURL = pinnedURL
    }

    func pin(at url: URL) {
        pinnedURL = url
    }

    /// Unpins the row. When it was reset and has not reloaded yet, the pinned address
    /// becomes its plain current address — not the address it had browsed to.
    func unpin() {
        if let pinnedURL, session.committedURL == nil {
            session.replaceCommittedURL(pinnedURL)
        }
        pinnedURL = nil
    }

    /// Unloads the session back to the pinned address (Close/reset), keeping the row.
    /// The browsed address is discarded. No-op on normal tabs.
    func unloadToPinnedAddress() {
        guard let pinnedURL else { return }
        session.unloadToAddress(pinnedURL)
    }
}
