// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

extension SessionSnapshot2 {
    /// One-way, deterministic upgrade of a schema-1 snapshot to schema 2.
    ///
    /// Every schema-1 window's tabs become the Personal profile's default space,
    /// in window order then tab order. The selected tab is the first window's
    /// selected tab, and one window is restored with the first window's frame.
    /// This loses the multi-window arrangement once, on purpose: schema 2 shows
    /// a space in at most one window, and schema 1 has no space model to preserve.
    /// No named spaces are invented, and schema-1 window-group IDs are never reused
    /// as tab-group IDs: the restored space is Personal's default space, and the
    /// restored window takes the first group's ID (window IDs are a schema-2
    /// namespace that nothing else references).
    ///
    /// Deterministic: the same schema-1 value always upgrades to the same schema-2
    /// value. The input is already schema-1 validated; the result is re-validated
    /// through the throwing initializers and is valid by construction.
    static func upgraded(from snapshot: SessionSnapshot) throws -> SessionSnapshot2 {
        let result: SessionSnapshot2
        if let first = snapshot.groups.first {
            var tabs: [Session2Tab] = []
            for group in snapshot.groups {
                for tab in group.tabs {
                    tabs.append(try Session2Tab(id: tab.id, url: tab.url))
                }
            }
            let space = Session2SpaceRef.default(profileID: personalProfileID)
            let state = try Session2SpaceState(
                space: space,
                tabs: tabs,
                pinnedTabs: [],
                selectedTabID: first.selectedTabID,
                splits: []
            )
            let window = Session2Window(id: first.id, frame: first.frame, space: space)
            result = try SessionSnapshot2(windows: [window], spaces: [state], essentials: [])
        } else {
            // An empty group list becomes an empty but valid schema-2 session.
            result = try SessionSnapshot2(windows: [], spaces: [], essentials: [])
        }
        // A schema-1 document near the limit needs a few hundred more bytes as schema 2.
        // Check the canonical encoded size and refuse rather than return a session the
        // writer cannot persist. Tabs are never dropped to make it fit.
        _ = try result.encodedData()
        return result
    }
}

extension SessionSnapshot2: SessionDocument {
    /// Schema 2, or a schema-1 file upgraded in memory when its version is exactly 1.
    /// A load does not write the upgraded document back.
    static func loaded(from data: Data) throws -> SessionSnapshot2 {
        do {
            return try decoded(from: data)
        } catch let error as Session2Error {
            guard case .unsupportedVersion(SessionSnapshot.schemaVersion) = error else {
                throw storeError(error)
            }
        } catch {
            throw storeError(error)
        }
        do {
            let legacy = try SessionSnapshot.decoded(from: data)
            return try upgraded(from: legacy)
        } catch {
            throw storeError(error)
        }
    }

    static func storeError(_ error: Error) -> SessionStoreError {
        SessionStoreError.normalize(error)
    }
}
