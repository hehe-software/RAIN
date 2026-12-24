// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import GRDB

/// One certificate the person chose Always Visit for (mac-certificate-remember): a leaf, by
/// SHA-256, for one host and port in one profile.
struct RememberedCertificate: Equatable, Sendable, Identifiable {
    let profileID: UUID
    let host: String
    let port: Int
    let leaf: Data
    /// The certificate's own name, for the list in Settings.
    let subject: String
    let remembered: Date

    var id: String { "\(host)|\(port)|\(profileID.uuidString)" }
}

protocol CertificateExceptionStore: Sendable {
    /// Every profile's rows. Read once when the Library opens; later checks read memory.
    func all() -> [RememberedCertificate]
    /// One certificate per profile, host and port: a second one replaces the first.
    func remember(_ certificate: RememberedCertificate) -> Bool
    func forget(profileID: UUID, host: String, port: Int) -> Bool
}

/// The Library database's `browserCertificateExceptions`. Local only: nothing syncs or exports
/// the table. A profile's rows go with the profile, by the foreign key.
final class LibraryCertificateExceptionStore: CertificateExceptionStore, @unchecked Sendable {
    private let queue: DatabaseQueue
    private let enforcePermissions: BrowserLibraryStore.PermissionEnforcer
    init(queue: DatabaseQueue, enforcePermissions: @escaping BrowserLibraryStore.PermissionEnforcer) {
        self.queue = queue; self.enforcePermissions = enforcePermissions
    }

    func all() -> [RememberedCertificate] {
        do {
            return try queue.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT profileID, host, port, leaf, subject, remembered FROM browserCertificateExceptions
                    ORDER BY host, port
                    """).compactMap { row in
                    guard let profile = UUID(uuidString: row["profileID"]) else { return nil }
                    return RememberedCertificate(profileID: profile, host: row["host"], port: row["port"], leaf: row["leaf"],
                                                 subject: row["subject"],
                                                 remembered: Date(timeIntervalSince1970: row["remembered"]))
                }
            }
        } catch { FilterLog.log("browser-certificates", "remembered read failed"); return [] }
    }

    func remember(_ certificate: RememberedCertificate) -> Bool {
        do {
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO browserCertificateExceptions (profileID, host, port, leaf, subject, remembered)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(profileID, host, port) DO UPDATE SET
                        leaf = excluded.leaf, subject = excluded.subject, remembered = excluded.remembered
                    """, arguments: [certificate.profileID.uuidString, certificate.host, certificate.port, certificate.leaf,
                                     certificate.subject, certificate.remembered.timeIntervalSince1970])
                try enforcePermissions(queue.path, .writeFailed)
            }
            return true
        } catch { FilterLog.log("browser-certificates", "remembered write failed"); return false }
    }

    func forget(profileID: UUID, host: String, port: Int) -> Bool {
        do {
            try queue.write { db in
                try db.execute(sql: "DELETE FROM browserCertificateExceptions WHERE profileID = ? AND host = ? AND port = ?",
                               arguments: [profileID.uuidString, host, port])
                try enforcePermissions(queue.path, .writeFailed)
            }
            return true
        } catch { FilterLog.log("browser-certificates", "remembered delete failed"); return false }
    }
}
