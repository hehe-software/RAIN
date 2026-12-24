// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import GRDB

final class LibraryMediaCaptureSettingsStore: MediaCaptureSettingsStore, @unchecked Sendable {
    private let queue: DatabaseQueue
    private let enforcePermissions: BrowserLibraryStore.PermissionEnforcer
    init(queue: DatabaseQueue, enforcePermissions: @escaping BrowserLibraryStore.PermissionEnforcer) {
        self.queue = queue; self.enforcePermissions = enforcePermissions
    }
    func choice(for origin: MediaCaptureOrigin, device: MediaCaptureDevice, profileID: UUID) -> MediaCaptureChoice {
        do {
            let raw = try queue.read { db in
                try String.fetchOne(db, sql: "SELECT choice FROM browserMediaCapture WHERE profileID = ? AND origin = ? AND device = ?",
                    arguments: [profileID.uuidString, origin.key, device.rawValue])
            }
            return raw.flatMap(MediaCaptureChoice.init(rawValue:)) ?? .ask
        } catch {
            FilterLog.log("browser-media", "permission read failed")
            return .ask
        }
    }
    func setChoice(_ choice: MediaCaptureChoice, for origin: MediaCaptureOrigin, device: MediaCaptureDevice, profileID: UUID) {
        do {
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO browserMediaCapture (profileID, origin, device, choice) VALUES (?, ?, ?, ?)
                    ON CONFLICT(profileID, origin, device) DO UPDATE SET choice = excluded.choice
                    """, arguments: [profileID.uuidString, origin.key, device.rawValue, choice.rawValue])
                try enforcePermissions(queue.path, .writeFailed)
            }
        } catch { FilterLog.log("browser-media", "permission write failed") }
    }
}
