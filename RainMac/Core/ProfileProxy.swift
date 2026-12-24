// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Network
import WebKit

/// A profile's proxy (mac-proxy): every tab of the profile's sessions connects through it.
struct ProfileProxy: Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case off, http, socks5

        var title: String {
            switch self {
            case .off: "Off"
            case .http: "HTTP (CONNECT)"
            case .socks5: "SOCKS5"
            }
        }
    }

    var kind: Kind = .off
    var host = ""
    var port = 0
    /// Hosts that connect directly.
    var bypass: [String] = []

    static let off = ProfileProxy()

    /// Off, or a bare host and a port in 1–65535. A bare host has no scheme, path, user,
    /// space or port of its own; colons only in an IPv6 address.
    var isValid: Bool {
        guard kind != .off else { return true }
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, (1...65535).contains(port),
              !trimmed.contains(where: { " /@\\?#".contains($0) }) else { return false }
        let colons = trimmed.filter { $0 == ":" }.count
        return colons == 0 || colons >= 2
    }

    /// What WebKit's data store takes; empty when off or invalid.
    var configurations: [ProxyConfiguration] {
        guard kind != .off, isValid, let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return [] }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host.trimmingCharacters(in: .whitespaces)), port: nwPort)
        var configuration = kind == .http
            ? ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
            : ProxyConfiguration(socksv5Proxy: endpoint)
        configuration.excludedDomains = bypass.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return [configuration]
    }
}

/// Saved proxies per profile on this Mac.
@MainActor
final class ProfileProxyStore {
    /// The app's: the sidebar widths' suite (isolated in the test host).
    static var shared = ProfileProxyStore(defaults: SidebarWidthStore.app.defaults)

    private let defaults: UserDefaults
    init(defaults: UserDefaults) { self.defaults = defaults }

    func proxy(for profileID: UUID) -> ProfileProxy {
        guard let data = defaults.data(forKey: Self.key(profileID)),
              let proxy = try? JSONDecoder().decode(ProfileProxy.self, from: data), proxy.isValid else { return .off }
        return proxy
    }

    func set(_ proxy: ProfileProxy, for profileID: UUID) {
        if proxy.kind == .off { defaults.removeObject(forKey: Self.key(profileID)); return }
        guard proxy.isValid, let data = try? JSONEncoder().encode(proxy) else { return }
        defaults.set(data, forKey: Self.key(profileID))
    }

    /// Sets the profile's proxy on `store`, the one WebKit uses for that profile (Off clears it).
    func apply(to store: WKWebsiteDataStore, profileID: UUID) {
        store.proxyConfigurations = proxy(for: profileID).configurations
    }

    /// Only when the profile has a proxy: a store that never had one isn't touched.
    func applyIfSet(to store: WKWebsiteDataStore, profileID: UUID) {
        let configurations = proxy(for: profileID).configurations
        if !configurations.isEmpty { store.proxyConfigurations = configurations }
    }

    private static func key(_ profileID: UUID) -> String { "profileProxy.\(profileID.uuidString)" }
}
