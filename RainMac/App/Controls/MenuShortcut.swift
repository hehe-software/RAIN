// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// A control's tooltip with its menu command's shortcut, read from the main menu as it is now
/// (`mac-controls`), so a remapped key shows where it changed: "Find Next (⌘G)".
enum MenuShortcut {
    /// The shortcut of the menu item with `identifier`, as glyphs ("⇧⌘G"), or nil.
    @MainActor static func glyphs(identifier: String, in menu: NSMenu? = NSApp.mainMenu) -> String? {
        guard let menu else { return nil }
        for item in menu.items {
            if let submenu = item.submenu, let found = glyphs(identifier: identifier, in: submenu) { return found }
            guard item.identifier?.rawValue == identifier, !item.keyEquivalent.isEmpty else { continue }
            return ShortcutCatalog.glyphs(key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask).joined()
        }
        return nil
    }

    /// The shortcut of the first menu item that sends `action` and has one, or nil.
    @MainActor static func glyphs(action: Selector, in menu: NSMenu? = NSApp.mainMenu) -> String? {
        item(where: { $0.action == action }, in: menu).map(glyphs(of:))
    }

    /// The main menu's item that sends `action` and has a shortcut, so a popup menu can show it.
    @MainActor static func item(action: Selector, in menu: NSMenu? = NSApp.mainMenu) -> NSMenuItem? {
        item(where: { $0.action == action }, in: menu)
    }

    @MainActor private static func item(where matches: (NSMenuItem) -> Bool, in menu: NSMenu?) -> NSMenuItem? {
        guard let menu else { return nil }
        for item in menu.items {
            if let submenu = item.submenu, let found = self.item(where: matches, in: submenu) { return found }
            if matches(item), !item.keyEquivalent.isEmpty, !item.isHiddenOrHasHiddenAncestor { return item }
        }
        return nil
    }

    @MainActor private static func glyphs(of item: NSMenuItem) -> String {
        ShortcutCatalog.glyphs(key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask).joined()
    }

    @MainActor static func tooltip(_ title: String, identifier: String) -> String {
        glyphs(identifier: identifier).map { "\(title) (\($0))" } ?? title
    }
}
