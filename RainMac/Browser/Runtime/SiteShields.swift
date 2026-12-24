// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

/// Bumps when any per-site Shields row changes, so an open popover re-reads its
/// settings even when the page's counts and URL are unchanged.
@MainActor
@Observable
final class ShieldSettingsRevisions {
    static let shared = ShieldSettingsRevisions()
    private(set) var updateCount: UInt64 = 0

    func bump() {
        updateCount &+= 1
    }
}

/// Per-profile, per-host Shields. The app installs the library store once the database is open.
/// Until then, and in tests that do not install one, lookups use an empty memory store.
@MainActor
enum SiteShields {
    private static var backing: any SiteShieldSettingsStore = MemorySiteShieldSettingsStore()
    private static var pages: [ObjectIdentifier: PageRef] = [:]
    /// In-memory rows for one private epoch. Discarded with that epoch. Never written to `browserSiteShield`.
    private static var privateOverlays: [ObjectIdentifier: [String: SiteShieldSettings]] = [:]

    static var store: any SiteShieldSettingsStore { backing }

    /// Replaces the process store. Callers that need the previous store capture `store` first.
    static func install(_ store: any SiteShieldSettingsStore) {
        backing = store
        ShieldSettingsRevisions.shared.bump()
    }

    static func register(_ page: BrowserRuntime) {
        pages[ObjectIdentifier(page)] = PageRef(page)
    }

    static func unregister(_ page: BrowserRuntime) {
        pages.removeValue(forKey: ObjectIdentifier(page))
    }

    /// Stores `settings` for the (profile, registrable domain) pair of `host` and reloads that
    /// profile's tabs on the domain. A private `context` changes only that epoch's overlay and
    /// reloads only its own tabs. A nil context persists under Personal.
    static func setShields(_ settings: SiteShieldSettings, forHost host: String, context: BrowsingContext? = nil) {
        let key = registrable(host)
        guard !key.isEmpty else { return }
        if let context, context.mode == .privateBrowsing {
            var stored = settings
            stored.host = key
            var rows = privateOverlays[ObjectIdentifier(context)] ?? [:]
            rows[key] = stored
            privateOverlays[ObjectIdentifier(context)] = rows
            ShieldSettingsRevisions.shared.bump()
            reload(key, context: context, profileID: nil)
            return
        }
        let profileID = context?.profileID ?? BrowserProfile.personalID
        backing.setSiteShield(settings, for: host, profileID: profileID)
        ShieldSettingsRevisions.shared.bump()
        reload(key, context: context, profileID: profileID)
    }

    static func resolved(for url: URL, context: BrowsingContext?) -> SiteShieldSettings {
        let profileID = context?.profileID ?? BrowserProfile.personalID
        let base = SiteShieldSettings.resolved(for: url, store: backing, profileID: profileID)
        guard let context, context.mode == .privateBrowsing else { return base }
        guard let row = privateOverlays[ObjectIdentifier(context)]?[base.host] else { return base }
        return row
    }

    /// Drops the overlay for a private epoch. Called when the last private window of that epoch closes.
    static func discardPrivateOverlay(for context: BrowsingContext) {
        privateOverlays.removeValue(forKey: ObjectIdentifier(context))
        ShieldSettingsRevisions.shared.bump()
    }

    /// A private context reloads only that epoch's tabs; a normal change reloads only that
    /// profile's normal tabs (its context if one is known, its profile otherwise), so one
    /// profile's change never touches another's pages.
    private static func reload(_ key: String, context: BrowsingContext?, profileID: UUID?) {
        pages = pages.filter { $0.value.page != nil }
        for entry in pages.values {
            guard let page = entry.page else { continue }
            if let context, context.mode == .privateBrowsing {
                guard page.shieldsOwnerContext === context else { continue }
            } else if let profileID {
                guard let own = page.shieldsOwnerContext,
                      own.mode == .normal, own.profileID == profileID
                else { continue }
            }
            page.reloadMatchingShieldHost(key, context: context)
        }
    }

    private static func registrable(_ host: String) -> String {
        let domain = PublicSuffix.registrableDomain(host: host)
        if !domain.isEmpty { return domain }
        return host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private struct PageRef {
        weak var page: BrowserRuntime?
        init(_ page: BrowserRuntime) { self.page = page }
    }
}
