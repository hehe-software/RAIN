// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Tabs closed together, kept so one Restore puts them all back (`mac-tab-selection` D6). Only
/// captured state is kept, never a live page: a closed session is final, and a live web view
/// would keep its memory, process and sound.
struct ClosedTabBatch: Identifiable {
    struct Tab {
        let entry: ClosedTabEntry
        let space: SpaceKey
        /// Its index in the session's tab list when it closed.
        let index: Int
        /// Its place in the session's folder outline (a folder and an index there, or the top
        /// level), when the session has folders.
        let place: TabOutline.Place?
        /// Back/forward and scroll, when captured within the batch's budget.
        let state: SessionInteractionState?
    }

    /// Page state kept per batch, at most; tabs past it come back by address.
    static let stateBudget = 4 * 1024 * 1024

    let id = UUID()
    let tabs: [Tab]
    /// Splits whose panes all closed together, re-formed on Restore.
    let splits: [(space: SpaceKey, tabIDs: [UUID], layout: Session2Split.Layout)]
    /// The window's current tab, when it was among them.
    let currentID: UUID?
    /// The window the close happened in.
    let windowID: UUID?
    let isPrivate: Bool
    /// Closes made while this batch's toast showed, oldest first: one Restore brings back all
    /// of them, the newest first, so each comes back where it stood.
    var earlier: [ClosedTabBatch] = []
    var count: Int { tabs.count + earlier.reduce(0) { $0 + $1.count } }
    /// Every batch's id, this one's included.
    var ids: [UUID] { [id] + earlier.flatMap(\.ids) }
}
