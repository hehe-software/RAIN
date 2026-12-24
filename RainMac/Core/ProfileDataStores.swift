// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import WebKit

enum ProfileDataStoreError: Error, Equatable, Sendable {
    /// Personal is `WKWebsiteDataStore.default()`. Removing it would wipe the beta's logins.
    case personalStoreProtected
}

/// Which store serves a profile. Returned as a pure value so the production mapping
/// can be asserted without materializing the user's default store.
enum ProfileStoreMapping: Equatable, Sendable {
    /// `WKWebsiteDataStore.default()`. Personal in production only.
    case defaultStore
    /// `WKWebsiteDataStore(forIdentifier:)`.
    case identified(UUID)
}

/// Website data store for a profile. Not wired into the browser runtime yet.
/// Personal must stay on the default store so a 2026-09 library keeps its cookies.
enum ProfileDataStores {
    /// Pure mapping behind `websiteDataStore(for:)`. Production (`isolation` nil):
    /// Personal keeps the default store, every other profile gets its own identifier.
    /// XCTest host: Personal gets the per-run identifier from `TestHostIsolation`,
    /// so a hosted test never reads or clears the user's cookies and logins.
    nonisolated static func resolve(profileID: UUID, isolation personalStoreIdentifier: UUID?) -> ProfileStoreMapping {
        guard profileID == BrowserProfile.personalID else {
            return .identified(profileID)
        }
        if let personalStoreIdentifier {
            return .identified(personalStoreIdentifier)
        }
        return .defaultStore
    }

    @MainActor
    static func websiteDataStore(for profileID: UUID) -> WKWebsiteDataStore {
        let store: WKWebsiteDataStore
        switch resolve(profileID: profileID, isolation: TestHostIsolation.personalStoreIdentifier) {
        case .defaultStore:
            store = .default()
        case .identified(let identifier):
            #if DEBUG
            TestHostStoreRegistry.mark(identifier: identifier)
            #endif
            store = WKWebsiteDataStore(forIdentifier: identifier)
        }
        // The profile's proxy, if it has one (mac-proxy). A store without one is left alone:
        // touching its proxy settings would start its network session for nothing.
        ProfileProxyStore.shared.applyIfSet(to: store, profileID: profileID)
        return store
    }

    /// Removes a non-Personal store. Personal is refused before WebKit is asked.
    @MainActor
    static func removeWebsiteDataStore(for profileID: UUID, proxies given: ProfileProxyStore? = nil) async throws {
        let proxies = given ?? .shared
        guard profileID != BrowserProfile.personalID else {
            throw ProfileDataStoreError.personalStoreProtected
        }
        // A store with a proxy is held by the network process until the proxy is cleared
        // (mac-proxy); clear it, then retry briefly while the network session lets go.
        if proxies.proxy(for: profileID).kind != .off {
            proxies.set(.off, for: profileID)
            WKWebsiteDataStore(forIdentifier: profileID).proxyConfigurations = []
            for attempt in 0..<20 {
                do { return try await WKWebsiteDataStore.remove(forIdentifier: profileID) }
                catch where attempt < 19 { try? await Task.sleep(for: .milliseconds(100)) }
            }
        }
        try await WKWebsiteDataStore.remove(forIdentifier: profileID)
    }

    /// XCTest host teardown: removes the per-run store that replaced Personal.
    /// Best effort; failure leaves an orphaned per-run directory, not user data.
    /// `TestHostIsolation.personalStoreIdentifier` is nil in production, where the
    /// default store must never be removed, so this does nothing there.
    @MainActor
    static func removeIsolatedPersonalStore() async {
        guard let identifier = TestHostIsolation.personalStoreIdentifier else { return }
        try? await WKWebsiteDataStore.remove(forIdentifier: identifier)
    }
}

/// Website data stores of deleted profiles that WebKit hasn't released yet.
///
/// Deleting a profile completes once its rows are
/// gone; its store is removed afterwards. WebKit can keep a just-closed store "in use" by
/// the network process for longer than 10 s, so a removal that doesn't finish is kept
/// here and retried at the next launch, before any web view exists. The list holds only
/// profile IDs, in the app's own defaults (an isolated suite in the test host).
@MainActor
enum PendingProfileStoreRemovals {
    static let key = "pending_profile_store_removals"
    private static var defaults: UserDefaults { TestHostIsolation.defaults }

    static var ids: [UUID] {
        (defaults.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:))
    }

    static func add(_ id: UUID) {
        var stored = defaults.stringArray(forKey: key) ?? []
        guard !stored.contains(id.uuidString) else { return }
        stored.append(id.uuidString)
        defaults.set(stored, forKey: key)
    }

    static func remove(_ id: UUID) {
        let stored = (defaults.stringArray(forKey: key) ?? []).filter { $0 != id.uuidString }
        defaults.set(stored, forKey: key)
    }

    /// Launch: retries every pending removal once. A failure stays for the next launch.
    static func drain(remove: (UUID) async throws -> Void = removeIfPresent) async {
        for id in ids {
            do {
                try await remove(id)
                Self.remove(id)
            } catch {
                continue
            }
        }
    }

    /// A store WebKit no longer lists is already gone.
    static func removeIfPresent(_ id: UUID) async throws {
        guard await WKWebsiteDataStore.allDataStoreIdentifiers.contains(id) else { return }
        try await ProfileDataStores.removeWebsiteDataStore(for: id)
    }
}
