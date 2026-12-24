// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AuthenticationServices
import Foundation

/// Shared by the provider and its regression flow. Displaying all logins never
/// changes the service against which selection is checked.
enum CredentialServiceMatching {
    enum Decision: Equatable { case matched, confirmationRequired, forbidden }

    static func matches(_ login: LoginSummary, service: ASCredentialServiceIdentifier) -> Bool {
        if service.type == .URL {
            guard let url = URL(string: service.identifier), let origin = LoginOrigin(url: url) else { return false }
            guard let savedHost = SiteIdentity.normalizedHost(login.origin.host),
                  let requestedHost = SiteIdentity.normalizedHost(origin.host),
                  let saved = LoginOrigin(scheme: login.origin.scheme, host: savedHost, port: login.origin.port),
                  let requested = LoginOrigin(scheme: origin.scheme, host: requestedHost, port: origin.port) else { return false }
            return saved.canFill(requested)
        }
        guard let domain = SiteIdentity.normalizedHost(service.identifier),
              let host = SiteIdentity.normalizedHost(login.origin.host),
              SiteIdentity.sameSite(host, domain) else { return false }
        return host == domain || host.hasSuffix("." + domain)
    }

    static func decision(_ login: LoginSummary, services: [ASCredentialServiceIdentifier]) -> Decision {
        // An insecure destination is forbidden even if another identifier matches.
        // Invalid URL requests also fail closed, rather than inviting an override.
        for service in services where service.type == .URL {
            guard let url = URL(string: service.identifier), let origin = LoginOrigin(url: url) else { return .forbidden }
            if login.origin.isSecure && !origin.isSecure { return .forbidden }
        }
        return services.contains { matches(login, service: $0) } ? .matched : .confirmationRequired
    }
}
