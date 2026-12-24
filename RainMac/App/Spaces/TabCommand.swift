// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Sidebar and Tab-menu actions for one tab. The raw value is the menu item identifier.
enum TabCommand: String, Equatable, Sendable {
    case reload, duplicate, copyLink, close, closeOthers, closeBelow
    case pin
    case unpin
    case reset
    case replace
    case addEssential
    case removeEssential
    /// Puts the tab to sleep (mac-tab-sleep D2).
    case sleep
    /// Adds the tab's site to the never-sleep list, or removes the site that covers it (D7).
    case neverSleepSite
}

/// Pin Tab keeps the tab pinned in its own session; the tiles are the pins every session
/// of the profile shows.
enum TabCommandTitle {
    static let pin = "Pin Tab"
    static let unpin = "Unpin Tab"
    static let reset = "Reset to Pinned Address"
    static let replace = "Use Current Address as Pinned"
    static let addEssential = "Pin to All Sessions"
    static let removeEssential = "Unpin Tab"
}

/// What the Tab menu and a tab's context menu can do right now.
struct TabCommandState: Equatable, Sendable {
    enum Role: Equatable, Sendable {
        case normal
        case pinned
        case essential
    }

    var canReload = false
    var canDuplicate = false
    var canCopyLink = false
    var canCloseOthers = false
    var canCloseBelow = false

    func allows(_ command: TabCommand) -> Bool {
        switch command {
        case .reload: canReload
        case .duplicate: canDuplicate
        case .copyLink: canCopyLink
        case .close: true
        case .closeOthers: canCloseOthers
        case .closeBelow: canCloseBelow
        case .pin: canPin
        case .unpin: canUnpin
        case .reset: canReset
        case .replace: canReplace
        case .addEssential: canAddEssential
        case .removeEssential: canRemoveEssential
        case .sleep: canSleep
        case .neverSleepSite: sleepSite != nil
        }
    }

    var role: Role
    var profileID: UUID?
    /// A normal tab with a committed web address, in a profile (not a private window):
    /// pinned in its own session.
    var canPin: Bool
    var canUnpin: Bool
    /// The current address differs from `pinnedURL`.
    var canReset: Bool
    /// A pin or an essential with a web address that can replace `pinnedURL`.
    var canReplace: Bool
    /// A web address that can become a tile every session shows. False at the point of use
    /// when the grid is full; the add is then refused with a message.
    var canAddEssential: Bool
    var canRemoveEssential: Bool
    /// Awake and off screen (mac-tab-sleep D2).
    var canSleep = false
    /// The tab's site for Never Sleep This Site, and whether a listed site covers it (D7).
    var sleepSite: String?
    var siteNeverSleeps = false
}
