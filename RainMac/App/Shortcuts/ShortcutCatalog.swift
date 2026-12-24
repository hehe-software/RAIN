// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The Keyboard Shortcuts panel's rows, read from the menus as they are when it opens
/// (mac-panes; mac-keyboard's registry replaces this walk when it lands).
struct ShortcutCatalog: Equatable {
    struct Row: Equatable, Identifiable {
        var id: String
        var title: String
        /// One glyph per keycap: modifiers in the system's order, then the key.
        var keys: [String]
        /// Title, glyphs and spelled-out key names, lowercased, for search.
        var searchText: String
    }

    struct Section: Equatable, Identifiable {
        var title: String
        var rows: [Row]
        var id: String { title }
    }

    var sections: [Section]

    /// Every visible item with a key equivalent, grouped by its top-level menu, including the
    /// Option alternates. Submenus are flattened into their top-level menu; hidden items and
    /// separators are skipped. Settings leaves out the site shortcuts, which it lists in their
    /// own group and never searches (`mac-site-shortcuts` D6).
    @MainActor
    static func make(from menu: NSMenu?, excludingSiteShortcuts: Bool = false) -> ShortcutCatalog {
        guard let menu else { return ShortcutCatalog(sections: []) }
        var sections: [Section] = []
        for top in menu.items where !top.isHidden {
            guard let submenu = top.submenu else { continue }
            var rows: [Row] = []
            var seen = Set<String>()
            collect(submenu, into: &rows, seen: &seen, path: top.title, excludingSiteShortcuts: excludingSiteShortcuts)
            if !rows.isEmpty { sections.append(Section(title: top.title, rows: rows)) }
        }
        return ShortcutCatalog(sections: sections)
    }

    /// Settings' list and search: the menus without the site shortcuts.
    @MainActor
    static func forSettings(from menu: NSMenu?) -> ShortcutCatalog {
        make(from: menu, excludingSiteShortcuts: true)
    }

    @MainActor
    private static func collect(_ menu: NSMenu, into rows: inout [Row], seen: inout Set<String>, path: String,
                                excludingSiteShortcuts: Bool) {
        // Let the menu's own delegate fill a lazily built submenu before reading it.
        menu.delegate?.menuNeedsUpdate?(menu)
        for item in menu.items where (!item.isHidden || item.isAlternate) && !item.isSeparatorItem {
            if let submenu = item.submenu {
                collect(submenu, into: &rows, seen: &seen, path: path + "/" + item.title, excludingSiteShortcuts: excludingSiteShortcuts)
                continue
            }
            guard !item.keyEquivalent.isEmpty, !item.title.isEmpty else { continue }
            if excludingSiteShortcuts, item.identifier?.rawValue.hasPrefix(SiteShortcutRules.menuIdentifierPrefix) == true { continue }
            let keys = glyphs(key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask)
            let id = path + "/" + item.title + "/" + keys.joined()
            guard seen.insert(id).inserted else { continue }
            rows.append(Row(id: id, title: item.title, keys: keys,
                            searchText: searchText(title: item.title, keys: keys)))
        }
    }

    /// The rows whose title or shortcut matches every word of `query`.
    func filtered(by query: String) -> ShortcutCatalog {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return self }
        return ShortcutCatalog(sections: sections.compactMap { section in
            let rows = section.rows.filter { row in words.allSatisfy { row.searchText.contains($0) } }
            return rows.isEmpty ? nil : Section(title: section.title, rows: rows)
        })
    }

    // MARK: Glyphs

    static func glyphs(key: String, modifiers: NSEvent.ModifierFlags) -> [String] {
        var flags = modifiers.intersection(.deviceIndependentFlagsMask)
        // An uppercase letter as a key equivalent means Shift.
        if key.count == 1, key.uppercased() == key, key.lowercased() != key { flags.insert(.shift) }
        var keys: [String] = []
        if flags.contains(.control) { keys.append("⌃") }
        if flags.contains(.option) { keys.append("⌥") }
        if flags.contains(.shift) { keys.append("⇧") }
        if flags.contains(.command) { keys.append("⌘") }
        keys.append(keyGlyph(key))
        return keys
    }

    private static func keyGlyph(_ key: String) -> String {
        guard let scalar = key.unicodeScalars.first else { return key }
        switch Int(scalar.value) {
        case 0x0D, 0x03: return "↩"
        case 0x08, 0x7F: return "⌫"
        case NSDeleteFunctionKey: return "⌦"
        case 0x1B: return "⎋"
        case 0x09: return "⇥"
        case 0x20: return "Space"
        case NSUpArrowFunctionKey: return "↑"
        case NSDownArrowFunctionKey: return "↓"
        case NSLeftArrowFunctionKey: return "←"
        case NSRightArrowFunctionKey: return "→"
        case NSHomeFunctionKey: return "↖"
        case NSEndFunctionKey: return "↘"
        case NSPageUpFunctionKey: return "⇞"
        case NSPageDownFunctionKey: return "⇟"
        case NSF1FunctionKey ... NSF35FunctionKey: return "F\(Int(scalar.value) - NSF1FunctionKey + 1)"
        default: return key.uppercased()
        }
    }

    private static let spelled: [String: String] = [
        "⌃": "ctrl control", "⌥": "opt option alt", "⇧": "shift", "⌘": "cmd command",
        "↩": "return enter", "⌫": "delete backspace", "⌦": "forward delete", "⎋": "esc escape",
        "⇥": "tab", "↑": "up arrow", "↓": "down arrow", "←": "left arrow", "→": "right arrow",
    ]

    private static func searchText(title: String, keys: [String]) -> String {
        let names = keys.map { spelled[$0] ?? $0 }.joined(separator: " ")
        return (title + " " + keys.joined() + " " + names).lowercased()
    }
}
