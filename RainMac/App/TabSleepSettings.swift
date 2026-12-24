// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

/// When tabs off screen go to sleep, and the sites that never do (mac-tab-sleep D3, D7).
/// App-wide, in the app's defaults.
@MainActor
@Observable
final class TabSleepSettings {
    static let shared = TabSleepSettings()
    static let timingKey = "browser_tab_sleep_timing"
    static let sitesKey = "browser_tab_sleep_never_sites"
    static let maximumSites = 200

    enum Timing: String, CaseIterable, Sendable {
        case fifteenMinutes = "15m", thirtyMinutes = "30m", oneHour = "1h", twoHours = "2h", fourHours = "4h"
        case memoryOnly = "memory", never = "never"

        /// Off screen this long, a tab sleeps. Nil: only memory pressure, or never.
        var idleTime: TimeInterval? {
            switch self {
            case .fifteenMinutes: 15 * 60
            case .thirtyMinutes: 30 * 60
            case .oneHour: 60 * 60
            case .twoHours: 2 * 60 * 60
            case .fourHours: 4 * 60 * 60
            case .memoryOnly, .never: nil
            }
        }

        var displayName: String {
            switch self {
            case .fifteenMinutes: "After 15 minutes"
            case .thirtyMinutes: "After 30 minutes"
            case .oneHour: "After 1 hour"
            case .twoHours: "After 2 hours"
            case .fourHours: "After 4 hours"
            case .memoryOnly: "Only when memory is low"
            case .never: "Never"
            }
        }
    }

    private let defaults: UserDefaults

    var timing: Timing {
        didSet { defaults.set(timing.rawValue, forKey: Self.timingKey) }
    }

    /// Hosts without `www.`, sorted; each covers its subdomains.
    private(set) var neverSleepSites: [String] {
        didSet { defaults.set(neverSleepSites, forKey: Self.sitesKey) }
    }

    init(defaults: UserDefaults = TestHostIsolation.defaults) {
        self.defaults = defaults
        timing = defaults.string(forKey: Self.timingKey).flatMap(Timing.init(rawValue:)) ?? .oneHour
        let stored = defaults.stringArray(forKey: Self.sitesKey) ?? []
        neverSleepSites = Array(Set(stored.compactMap(Self.site(ofHost:)))).sorted().prefix(Self.maximumSites).map { $0 }
    }

    /// The site a page belongs to, for the list: its host, lowercased, without `www.`.
    static func site(of url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return site(ofHost: url.host())
    }

    static func site(ofHost host: String?) -> String? {
        guard var host = host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". ")), !host.isEmpty,
              host.count <= 253 else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host.isEmpty ? nil : host
    }

    /// The listed site that covers `url`, if any.
    func neverSleepSite(covering url: URL?) -> String? {
        guard let host = url?.host()?.lowercased() else { return nil }
        return neverSleepSites.first { host == $0 || host.hasSuffix("." + $0) }
    }

    func setNeverSleeps(_ site: String, _ on: Bool) {
        guard let site = Self.site(ofHost: site) else { return }
        var sites = Set(neverSleepSites)
        if on {
            guard sites.count < Self.maximumSites else { return }
            sites.insert(site)
        } else {
            sites.remove(site)
        }
        neverSleepSites = sites.sorted()
    }
}
