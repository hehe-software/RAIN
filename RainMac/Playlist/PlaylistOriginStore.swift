// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import GRDB
import WebKit

/// Whether a Playlist row's origin profile is still in the open library.
enum PlaylistProfilePresence: Equatable, Sendable {
    /// `browserProfile` has this id.
    case exists
    /// The library is open and `browserProfile` has no such row.
    case confirmedAbsent
    /// The library is closed, or the query failed. Not deletion.
    case unknown
}

/// The data store recovery may use for one Playlist row.
/// A missing id, or an id that is no longer a profile, gets a fresh nonpersistent store.
/// Personal's store is used only when that profile still exists.
/// A failed lookup stays nonpersistent too: an error must not open Personal's store.
@MainActor
enum PlaylistOriginStore {
    static func dataStore(
        for item: PlaylistItem,
        profileExists: (UUID) -> Bool = profileExists(_:),
        persistentStore: (UUID) -> WKWebsiteDataStore = ProfileDataStores.websiteDataStore(for:)
    ) -> WKWebsiteDataStore {
        guard let id = item.browserProfileID, profileExists(id) else {
            return .nonPersistent()
        }
        return persistentStore(id)
    }

    /// Confirmed membership only. A closed library, a failed query, and a missing row are all false.
    /// Shelf ownership uses `profilePresence`, because false here is not confirmed deletion.
    static func profileExists(_ id: UUID) -> Bool {
        profilePresence(id) == .exists
    }

    /// Closed library is `.unknown`, not absence. A thrown query is `.unknown`. An empty row is `.confirmedAbsent`.
    static func profilePresence(_ id: UUID) -> PlaylistProfilePresence {
        guard let queue = PlaylistCenter.queue else { return .unknown }
        do {
            let found = try queue.read { db in
                try Row.fetchOne(
                    db,
                    sql: "SELECT id FROM browserProfile WHERE id = ?",
                    arguments: [id.uuidString]
                ) != nil
            }
            return found ? .exists : .confirmedAbsent
        } catch {
            return .unknown
        }
    }
}
