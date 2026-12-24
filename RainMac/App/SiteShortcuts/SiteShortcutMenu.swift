// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// View ▸ Split ▸ Site Shortcuts (`mac-site-shortcuts` D3): one item per shortcut, with its
/// combination as the item's key equivalent. AppKit and WebKit then route the key the way the
/// owner chose: an ⌥ combination types in a focused field, Rain's or a page's, and opens the
/// site everywhere else; a ⌘ combination reaches a focused page first. The items' action is a
/// responder action of the browser window, so they act only while a browser window is key.
@MainActor
final class SiteShortcutMenu: NSObject {
    static let shared = SiteShortcutMenu()

    private weak var menu: NSMenu?
    private var installed: [NSMenuItem] = []
    private var store: SiteShortcutStore = .shared
    private var observer: NSObjectProtocol?

    /// Appends the section to `menu` and keeps it current. Tests pass their own store.
    func install(into menu: NSMenu, store: SiteShortcutStore? = nil) {
        installed.forEach { $0.menu?.removeItem($0) }
        installed = []
        self.menu = menu
        let store = store ?? .shared
        self.store = store
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(forName: SiteShortcutStore.didChange, object: store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
        rebuild()
    }

    func rebuild() {
        guard let menu else { return }
        installed.forEach { $0.menu?.removeItem($0) }
        installed = []
        let shortcuts = store.shortcuts
        guard !shortcuts.isEmpty else { return }
        var items: [NSMenuItem] = [.separator(), .sectionHeader(title: "Site Shortcuts")]
        for shortcut in shortcuts {
            let item = NSMenuItem(title: shortcut.title, action: #selector(BrowserWindowController.openSiteShortcut(_:)), keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier(SiteShortcutRules.menuIdentifierPrefix + shortcut.id.uuidString)
            item.representedObject = shortcut.id
            item.toolTip = shortcut.address.absoluteString
            // A shortcut a menu command or macOS took over since it was saved keeps no key (D4).
            if SiteShortcutRules.refusal(for: shortcut.chord, shortcutID: shortcut.id, shortcuts: shortcuts,
                                         menu: NSApp.mainMenu ?? menu) == nil {
                item.keyEquivalent = shortcut.chord.key
                item.keyEquivalentModifierMask = shortcut.chord.modifiers
            }
            items.append(item)
        }
        items.forEach(menu.addItem)
        installed = items
    }

    /// The site item whose combination `event` is on a non-Latin layout, where the menu can't
    /// match the letter itself (D3). Latin layouts are left to the menu.
    func item(matchingNonLatin event: NSEvent) -> NSMenuItem? {
        installed.first { item in
            guard let id = item.representedObject as? UUID, !item.keyEquivalent.isEmpty,
                  let shortcut = store.shortcut(id) else { return false }
            return shortcut.chord.matches(event, nonLatinOnly: true)
        }
    }

    /// The shortcut a site item names.
    func shortcut(for item: NSMenuItem) -> SiteShortcut? {
        (item.representedObject as? UUID).flatMap(store.shortcut)
    }

    /// The items, for tests.
    var items: [NSMenuItem] { installed.filter { $0.representedObject is UUID } }
}
