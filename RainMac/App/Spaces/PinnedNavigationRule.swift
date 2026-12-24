// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Why a navigation is being considered for a pinned tab or an essential.
enum PinnedNavigationTrigger: Equatable, Sendable {
    /// A GET navigation with a real click or key that has not yet opened a tab.
    case userActivated
    /// A server redirect, script, timer, meta refresh, reload, or back-forward. Stays.
    case unsolicited
    /// A form POST. Stays, so the request body is not dropped.
    case post
    /// A subframe. The rule does not apply.
    case subframe
}

/// What a pinned tab or an essential should do with one navigation.
enum PinnedNavigationDecision: Equatable, Sendable {
    /// Continue in this tab.
    case stay
    /// The user opened another site. The caller opens a normal tab and cancels this load.
    case openInNewTab
}

/// Off-site rule for a pinned tab or an essential. Pure: no session and no web view.
///
/// Only a user-activated GET to another site opens a new tab. Unsolicited navigations
/// and form POSTs stay, so a sign-in redirect keeps working and a POST body is not lost.
/// Same site is the registrable domain from `SiteIdentity` (the full Public Suffix List).
/// Shields keeps its trimmed `PublicSuffix`.
enum PinnedNavigationRule {
    static func decide(
        current: URL?,
        destination: URL,
        trigger: PinnedNavigationTrigger
    ) -> PinnedNavigationDecision {
        switch trigger {
        case .subframe, .unsolicited, .post:
            return .stay
        case .userActivated:
            guard let current, sameSite(current, destination) == false else { return .stay }
            return .openInNewTab
        }
    }

    /// Same registrable domain. Scheme is ignored. An IP address and `localhost` match by exact host.
    static func sameSite(_ left: URL, _ right: URL) -> Bool {
        SiteIdentity.sameSite(host(left), host(right))
    }

    private static func host(_ url: URL) -> String {
        url.host() ?? url.host ?? ""
    }
}
