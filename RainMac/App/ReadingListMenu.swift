// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The Reading List menu items: Add to Reading List (⌘⇧D) in the Bookmarks menu, and the
/// Reading List window (⌥⌘R) in the Window menu. Installed once from `RainMacApp.installMenus()`.
///
/// ⌥⌘R does not collide with the menus already installed: Reload is ⌘R, Show Reader is ⌘⇧R,
/// Downloads is ⌥⌘L, and Show All Bookmarks is ⌥⌘B. ⌘⇧D does not collide with Add Bookmark (⌘D).
enum ReadingListMenu {
    static let addKeyEquivalent = "d"
    static let addModifiers: NSEvent.ModifierFlags = [.command, .shift]
    static let showKeyEquivalent = "r"
    static let showModifiers: NSEvent.ModifierFlags = [.command, .option]

    /// A page that can be added, scoped to that tab's profile.
    struct Addition: Equatable {
        var url: URL
        var profileID: UUID
    }

    /// Nil for a private window and for any page that is not http(s).
    static func addition(isPrivate: Bool, url: URL?, profileID: UUID) -> Addition? {
        addition(isPrivate: isPrivate, url: url, profileID: profileID, libraryAvailable: true)
    }

    /// The Bookmarks menu and the command bar share this. `libraryAvailable` is false when the
    /// database failed to open, so the command stays disabled instead of dropping the write.
    static func addition(
        isPrivate: Bool,
        url: URL?,
        profileID: UUID,
        libraryAvailable: Bool
    ) -> Addition? {
        guard libraryAvailable, !isPrivate, let url, SessionTab.isCommittedWebURL(url) else { return nil }
        return Addition(url: url, profileID: profileID)
    }

    static func install(
        into mainMenu: NSMenu,
        target: AnyObject?,
        addAction: Selector,
        showAction: Selector
    ) {
        let add = NSMenuItem(title: "Add to Reading List", action: addAction, keyEquivalent: addKeyEquivalent)
        add.keyEquivalentModifierMask = addModifiers
        add.target = target
        if let bookmarks = mainMenu.item(withTitle: "Bookmarks")?.submenu {
            // Right after Add Bookmark….
            let index = bookmarks.items.firstIndex { $0.title.hasPrefix("Add Bookmark") }
                .map { $0 + 1 }
                ?? bookmarks.items.count
            bookmarks.insertItem(add, at: index)
        }

        let show = NSMenuItem(title: "Reading List", action: showAction, keyEquivalent: showKeyEquivalent)
        show.keyEquivalentModifierMask = showModifiers
        show.target = target
        if let window = mainMenu.item(withTitle: "Window")?.submenu {
            // After the tab navigation items, before the window list.
            let index = window.items.lastIndex(where: { $0.isSeparatorItem }) ?? window.items.count
            window.insertItem(show, at: index)
        }
    }
}
