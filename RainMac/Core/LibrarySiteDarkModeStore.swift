// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropDarkMode
import Foundation
import GRDB

final class LibrarySiteDarkModeStore: SiteDarkModeStore, @unchecked Sendable {
    private let queue: DatabaseQueue
    private let enforcePermissions: BrowserLibraryStore.PermissionEnforcer
    init(queue: DatabaseQueue, enforcePermissions: @escaping BrowserLibraryStore.PermissionEnforcer) {
        self.queue = queue; self.enforcePermissions = enforcePermissions
    }
    func choice(host: String, profileID: UUID) -> SiteDarkModeChoice {
        do {
            let raw = try queue.read { db in
                try String.fetchOne(db, sql: "SELECT mode FROM browserSiteDarkMode WHERE profileID = ? AND host = ?",
                                    arguments: [profileID.uuidString, host])
            }
            return raw.flatMap(SiteDarkModeChoice.init(rawValue:)) ?? .default
        } catch { FilterLog.log("browser-dark", "site rule read failed"); return .default }
    }
    func hasOn(profileID: UUID) -> Bool {
        do {
            return try queue.read { db in
                try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM browserSiteDarkMode WHERE profileID = ? AND mode = 'on')",
                                  arguments: [profileID.uuidString]) ?? false
            }
        } catch { FilterLog.log("browser-dark", "site rule read failed"); return false }
    }
    /// Deletes every profile's On choices; Off choices stay.
    func removeOnChoices() {
        do {
            try queue.write { db in
                try db.execute(sql: "DELETE FROM browserSiteDarkMode WHERE mode = 'on'")
                try enforcePermissions(queue.path, .writeFailed)
            }
        } catch { FilterLog.log("browser-dark", "site rule write failed") }
    }
    func setChoice(_ choice: SiteDarkModeChoice, host: String, profileID: UUID) {
        do {
            try queue.write { db in
                if choice == .default {
                    try db.execute(sql: "DELETE FROM browserSiteDarkMode WHERE profileID = ? AND host = ?", arguments: [profileID.uuidString, host])
                } else {
                    try db.execute(sql: """
                        INSERT INTO browserSiteDarkMode (profileID, host, mode, updated) VALUES (?, ?, ?, ?)
                        ON CONFLICT(profileID, host) DO UPDATE SET mode = excluded.mode, updated = excluded.updated
                        """, arguments: [profileID.uuidString, host, choice.rawValue, Date().timeIntervalSince1970])
                }
                try enforcePermissions(queue.path, .writeFailed)
            }
        } catch { FilterLog.log("browser-dark", "site rule write failed") }
    }
}
