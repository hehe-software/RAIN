// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import GRDB

/// Per-profile Shields. Personal's rows live in `browserSiteShield`, which keeps its
/// host-only primary key so a pre-v5 build sharing the container still reads and writes
/// them. Every other profile lives in `browserSiteShieldProfile`, keyed by (profileID, host).
/// Synchronous so navigation policy can read it.
final class LibrarySiteShieldSettingsStore: SiteShieldSettingsStore, @unchecked Sendable {
    private let queue: DatabaseQueue
    private let enforcePermissions: BrowserLibraryStore.PermissionEnforcer

    init(queue: DatabaseQueue, enforcePermissions: @escaping BrowserLibraryStore.PermissionEnforcer) {
        self.queue = queue
        self.enforcePermissions = enforcePermissions
    }

    func siteShield(for host: String, profileID: UUID) -> SiteShieldSettings? {
        guard let key = registrableKey(host) else { return nil }
        do {
            return try fetch(profileID: profileID, host: key).map(Self.settings)
        } catch {
            FilterLog.log("browser-shields", "site shield read failed")
            return nil
        }
    }

    func setSiteShield(_ settings: SiteShieldSettings, for host: String, profileID: UUID) {
        guard let key = registrableKey(host) else { return }
        let shield = BrowserSiteShield(
            profileID: profileID,
            host: key,
            shieldsEnabled: settings.shieldsEnabled,
            adsLevel: BrowserSiteShield.AdsLevel(rawValue: settings.adsLevel.rawValue) ?? .standard,
            blockScripts: settings.blockScripts,
            fingerprinting: BrowserSiteShield.Fingerprinting(rawValue: settings.fingerprinting.rawValue) ?? .standard,
            cookies: BrowserSiteShield.CookieMode(rawValue: settings.cookies.rawValue) ?? .thirdParty,
            updated: settings.updated
        )
        do {
            try upsert(shield)
        } catch {
            FilterLog.log("browser-shields", "site shield write failed")
        }
    }

    func fetch(host: String) throws -> BrowserSiteShield? {
        try fetch(profileID: BrowserProfile.personalID, host: host)
    }

    func fetch(profileID: UUID, host: String) throws -> BrowserSiteShield? {
        let key = try Self.validatedHost(host)
        guard profileID != BrowserProfile.personalID else {
            return try read { db in
                guard let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated
                    FROM browserSiteShield WHERE host = ?
                    """,
                    arguments: [key]
                ) else { return nil }
                return try Self.shield(row, profileID: BrowserProfile.personalID)
            }
        }
        return try read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT profileID, host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated
                FROM browserSiteShieldProfile WHERE profileID = ? AND host = ?
                """,
                arguments: [profileID.uuidString, key]
            ) else { return nil }
            return try Self.shield(row)
        }
    }

    func upsert(_ shield: BrowserSiteShield) throws {
        let key = try Self.validatedHost(shield.host)
        guard shield.updated.timeIntervalSince1970.isFinite else {
            throw BrowserLibraryStore.LibraryError.invalidTimestamp
        }
        try write { db in
            if shield.profileID == BrowserProfile.personalID {
                // Personal's rows keep the host-only key a pre-v5 build expects.
                try db.execute(
                    sql: """
                    INSERT INTO browserSiteShield
                        (host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(host) DO UPDATE SET
                        shieldsEnabled = excluded.shieldsEnabled,
                        adsLevel = excluded.adsLevel,
                        blockScripts = excluded.blockScripts,
                        fingerprinting = excluded.fingerprinting,
                        cookies = excluded.cookies,
                        updated = excluded.updated
                    """,
                    arguments: [
                        key,
                        shield.shieldsEnabled,
                        shield.adsLevel.rawValue,
                        shield.blockScripts,
                        shield.fingerprinting.rawValue,
                        shield.cookies.rawValue,
                        shield.updated.timeIntervalSince1970,
                    ]
                )
            } else {
                try db.execute(
                    sql: """
                    INSERT INTO browserSiteShieldProfile
                        (profileID, host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(profileID, host) DO UPDATE SET
                        shieldsEnabled = excluded.shieldsEnabled,
                        adsLevel = excluded.adsLevel,
                        blockScripts = excluded.blockScripts,
                        fingerprinting = excluded.fingerprinting,
                        cookies = excluded.cookies,
                        updated = excluded.updated
                    """,
                    arguments: [
                        shield.profileID.uuidString,
                        key,
                        shield.shieldsEnabled,
                        shield.adsLevel.rawValue,
                        shield.blockScripts,
                        shield.fingerprinting.rawValue,
                        shield.cookies.rawValue,
                        shield.updated.timeIntervalSince1970,
                    ]
                )
            }
        }
    }

    private func registrableKey(_ host: String) -> String? {
        let domain = PublicSuffix.registrableDomain(host: host)
        let key = domain.isEmpty ? host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : domain
        guard (1...BrowserLibraryStore.maximumURLLength).contains(key.count) else { return nil }
        return key
    }

    /// Trimmed host key. Empty and overlong hosts are refused. Case is kept as written.
    private static func validatedHost(_ host: String) throws -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...BrowserLibraryStore.maximumURLLength).contains(trimmed.count) else {
            throw BrowserLibraryStore.LibraryError.invalidHost
        }
        return trimmed
    }

    private static func settings(_ shield: BrowserSiteShield) -> SiteShieldSettings {
        SiteShieldSettings(
            host: shield.host,
            shieldsEnabled: shield.shieldsEnabled,
            adsLevel: SiteShieldSettings.AdsLevel(rawValue: shield.adsLevel.rawValue) ?? .standard,
            blockScripts: shield.blockScripts,
            fingerprinting: SiteShieldSettings.Fingerprinting(rawValue: shield.fingerprinting.rawValue) ?? .standard,
            cookies: SiteShieldSettings.CookieMode(rawValue: shield.cookies.rawValue) ?? .thirdParty,
            updated: shield.updated
        )
    }

    private static func shield(_ row: Row) throws -> BrowserSiteShield {
        let profileID = UUID(uuidString: try row.decode(String.self, forColumn: "profileID")) ?? BrowserProfile.personalID
        return try shield(row, profileID: profileID)
    }

    /// `profileID` comes from the row on `browserSiteShieldProfile`. The legacy
    /// `browserSiteShield` table has no profile column; its rows are Personal's.
    private static func shield(_ row: Row, profileID: UUID) throws -> BrowserSiteShield {
        let host = try row.decode(String.self, forColumn: "host")
        let shieldsEnabled = try row.decode(Bool.self, forColumn: "shieldsEnabled")
        let adsRaw = try row.decode(String.self, forColumn: "adsLevel")
        let blockScripts = try row.decode(Bool.self, forColumn: "blockScripts")
        let fingerprintRaw = try row.decode(String.self, forColumn: "fingerprinting")
        let cookiesRaw = try row.decode(String.self, forColumn: "cookies")
        let stamp = try row.decode(Double.self, forColumn: "updated")
        guard !host.isEmpty,
              stamp.isFinite,
              let adsLevel = BrowserSiteShield.AdsLevel(rawValue: adsRaw),
              let fingerprinting = BrowserSiteShield.Fingerprinting(rawValue: fingerprintRaw),
              let cookies = BrowserSiteShield.CookieMode(rawValue: cookiesRaw)
        else { throw BrowserLibraryStore.LibraryError.readFailed }
        return BrowserSiteShield(
            profileID: profileID,
            host: host,
            shieldsEnabled: shieldsEnabled,
            adsLevel: adsLevel,
            blockScripts: blockScripts,
            fingerprinting: fingerprinting,
            cookies: cookies,
            updated: Date(timeIntervalSince1970: stamp)
        )
    }

    private func write(_ updates: (Database) throws -> Void) throws {
        let enforcePermissions = self.enforcePermissions
        let path = queue.path
        do {
            try queue.write { db in
                try updates(db)
                try enforcePermissions(path, .writeFailed)
            }
        } catch let error as BrowserLibraryStore.LibraryError {
            throw error
        } catch {
            throw BrowserLibraryStore.LibraryError.writeFailed
        }
    }

    private func read<T>(_ value: (Database) throws -> T) throws -> T {
        do {
            return try queue.read(value)
        } catch let error as BrowserLibraryStore.LibraryError {
            throw error
        } catch {
            throw BrowserLibraryStore.LibraryError.readFailed
        }
    }
}
