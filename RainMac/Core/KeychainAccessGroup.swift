// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Security

/// The keychain group a build keeps the agent switch and saved passwords in (mac-agent-bridge
/// D2, D37), and the one it keeps its session-state key in (mac-session-state-at-rest D1). Each
/// is chosen from the signed entitlements, never from Info.plist.
enum KeychainAccessGroup {
    /// The daily Rain's group, shared with Rain for iOS: `<team>.hehe.software.rain.shared`.
    static let dailySuffix = ".hehe.software.rain.shared"
    /// Rain Dev's bundle ID, which is also the name of its own group.
    static let devIdentifier = "hehe.software.rain.dev"

    struct Signed: Equatable {
        var groups: [String]
        var applicationIdentifier: String?
    }

    /// This process's `keychain-access-groups` and application identifier, as signed.
    static func signed() -> Signed {
        guard let task = SecTaskCreateFromSelf(nil) else { return Signed(groups: []) }
        let groups = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String] ?? []
        let identifier = ["com.apple.application-identifier", "application-identifier"].lazy
            .compactMap { SecTaskCopyValueForEntitlement(task, $0 as CFString, nil) as? String }.first
        return Signed(groups: groups, applicationIdentifier: identifier)
    }

    /// Rain Dev, signed as `<team>.hehe.software.rain.dev`, uses exactly that group and never
    /// the daily one. Every other build uses the daily group. Nil: no group may be used.
    static func choose(_ signed: Signed) -> String? {
        if let own = devGroup(signed) { return signed.groups.contains(own) ? own : nil }
        return signed.groups.first { $0.hasSuffix(dailySuffix) }
    }

    /// Saved passwords make the same choice. The one difference: a build that lists no group
    /// keeps the store's old fallback to the daily name, which the keychain refuses unless the
    /// signature grants it. Rain Dev never takes that fallback.
    static func forPasswords(_ signed: Signed) -> String? {
        if devGroup(signed) != nil || !signed.groups.isEmpty { return choose(signed) }
        guard let team = signed.applicationIdentifier?.split(separator: ".").first else { return nil }
        return String(team) + dailySuffix
    }

    /// The daily Rain's own group on this Mac, which Rain for iOS never reads: `<team>.hehe.software.rain.forms`.
    static let formsSuffix = ".hehe.software.rain.forms"
    /// The daily Rain's bundle ID.
    static let dailyIdentifier = "hehe.software.rain"

    /// Where the session-state key lives, and form profiles' keys later
    /// (mac-session-state-at-rest D1, form profiles D2). Stricter than `choose`: Rain Dev gets
    /// its own group; a build signed as the daily Rain gets exactly its team's forms group; every
    /// other build, a debug-signed provider or direct build included, gets nil and keeps none of
    /// it. Never the group shared with Rain for iOS.
    static func forForms(_ signed: Signed) -> String? {
        if let own = devGroup(signed) { return signed.groups.contains(own) ? own : nil }
        guard let team = team(of: signed, signedAs: dailyIdentifier) else { return nil }
        let group = team + formsSuffix
        return signed.groups.contains(group) ? group : nil
    }

    /// Rain Dev keeps its saved passwords on this Mac only: it runs uncommitted code, and items
    /// synced in a group no shipped app reads would outlive it on every device (D37).
    static var signedAsRainDev: Bool { devGroup(signed()) != nil }

    /// `<team>.hehe.software.rain.dev` when the app is signed as Rain Dev: its group is its
    /// own application identifier.
    static func devGroup(_ signed: Signed) -> String? {
        team(of: signed, signedAs: devIdentifier) == nil ? nil : signed.applicationIdentifier
    }

    /// The team prefix when the application identifier is exactly `<team>.<bundleID>`.
    private static func team(of signed: Signed, signedAs bundleID: String) -> String? {
        guard let identifier = signed.applicationIdentifier, let dot = identifier.firstIndex(of: "."),
              dot != identifier.startIndex, identifier[identifier.index(after: dot)...] == bundleID
        else { return nil }
        return String(identifier[..<dot])
    }
}
