// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// One Reading List row. Uniqueness is `(profileID, url)` as stored, not a normalized key.
/// Adapted from iOS `BrowserReadingListEntry` at 5ff28c5.
nonisolated struct BrowserReadingListEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let url: URL
    let title: String
    let summary: String
    let thumbnail: Data?
    let created: Date
    let isRead: Bool
}
