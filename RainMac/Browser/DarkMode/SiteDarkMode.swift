// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropDarkMode
import Foundation
import Observation

@MainActor @Observable
final class SiteDarkMode {
    static let shared = SiteDarkMode()
    private(set) var revision: UInt64 = 0
    private(set) var store: any SiteDarkModeStore = MemorySiteDarkModeStore()
    private var overlays: [ObjectIdentifier: [String: SiteDarkModeChoice]] = [:]
    private var pages: [ObjectIdentifier: WeakPage] = [:]
    private struct WeakPage { weak var value: WebsiteDarkModeController? }

    static func key(_ host: String) -> String {
        PublicSuffix.registrableDomain(host: host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")))
    }
    func install(_ store: any SiteDarkModeStore) {
        self.store = store
        if needsEngine(context: nil) { DarkModeFixes.preload() }
        changed()
    }
    func register(_ page: WebsiteDarkModeController) { pages[ObjectIdentifier(page)] = WeakPage(value: page) }
    func unregister(_ page: WebsiteDarkModeController) { pages.removeValue(forKey: ObjectIdentifier(page)) }
    func noteState() { revision &+= 1 }
    func choice(host: String, context: BrowsingContext?) -> SiteDarkModeChoice {
        let key = Self.key(host)
        if let context, context.mode == .privateBrowsing,
           let row = overlays[ObjectIdentifier(context)]?[key], row != .default { return row }
        return store.choice(host: key, profileID: context?.mode == .privateBrowsing ? BrowserProfile.personalID : context?.profileID ?? BrowserProfile.personalID)
    }
    func needsEngine(context: BrowsingContext?) -> Bool {
        if BrowserAppearanceSettings.shared.websiteDarkMode != .off { return true }
        let profile = context?.mode == .privateBrowsing ? BrowserProfile.personalID : context?.profileID ?? BrowserProfile.personalID
        if store.hasOn(profileID: profile) { return true }
        return context.map { overlays[ObjectIdentifier($0)]?.values.contains(.on) == true } ?? false
    }
    func setChoice(_ choice: SiteDarkModeChoice, host: String, context: BrowsingContext?) {
        let key = Self.key(host)
        guard !key.isEmpty else { return }
        if let context, context.mode == .privateBrowsing {
            // Default removes the override and exposes Personal's current choice.
            overlays[ObjectIdentifier(context), default: [:]][key] = choice == .default ? nil : choice
        } else {
            store.setChoice(choice, host: key, profileID: context?.profileID ?? BrowserProfile.personalID)
        }
        changed(host: key, context: context)
    }
    /// Website Dark Mode was set to Off: no site stays dark. Ends every site's On, in all
    /// profiles and private windows; Off choices are kept. A site can be turned on again after.
    func endOnChoices() {
        overlays = overlays.mapValues { $0.filter { $0.value != .on } }
        // The memory store only stands in until the library opens.
        (store as? LibrarySiteDarkModeStore)?.removeOnChoices()
        changed()
    }
    func discardPrivateOverlay(for context: BrowsingContext) {
        overlays.removeValue(forKey: ObjectIdentifier(context)); revision &+= 1
    }
    private func changed(host: String? = nil, context: BrowsingContext? = nil) {
        revision &+= 1
        pages = pages.filter { $0.value.value != nil }
        for entry in pages.values {
            guard let page = entry.value else { continue }
            if let host {
                let own = page.context
                if let context, context.mode == .privateBrowsing {
                    guard own === context else { continue }
                } else {
                    let profile = own?.mode == .privateBrowsing ? BrowserProfile.personalID : own?.profileID ?? BrowserProfile.personalID
                    guard profile == (context?.profileID ?? BrowserProfile.personalID) else { continue }
                }
                // All pages in the affected profile must reconcile installation when its
                // first On rule is added/last removed; only the matching site re-applies.
                page.refresh(apply: Self.key(page.url?.host ?? "") == host)
            } else { page.refresh() }
        }
    }
}
