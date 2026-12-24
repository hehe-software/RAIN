// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The Command Palette's commands: every menu item that can run now against a browser window,
/// found and validated before the palette takes key, and run against the same receiver the
/// menu would use (mac-sessions D2).
@MainActor
struct PaletteCommands {
    struct Entry {
        var command: PaletteCommand
        var item: NSMenuItem
        var receiver: AnyObject
    }

    private(set) var entries: [Entry] = []

    /// The window the commands are being collected for, so a menu filled on demand (Move Tab
    /// to Folder) fills for it rather than for whichever window is key.
    private(set) static var collecting: BrowserWindowController?

    /// `controller` is the browser window the palette opens over: items without a target go
    /// to it (or, failing that, to whatever the app's responder chain would pick).
    init(menu: NSMenu?, for controller: BrowserWindowController, excluding excluded: Set<Selector>) {
        guard let menu else { return }
        Self.collecting = controller
        defer { Self.collecting = nil }
        for top in menu.items where !top.isHidden {
            guard let submenu = top.submenu else { continue }
            collect(submenu, path: top.title, prefix: "", controller: controller, excluded: excluded,
                    listsOnlyShortcuts: Self.contentMenus.contains(top.title))
        }
    }

    var commands: [PaletteCommand] { entries.map(\.command) }

    func run(_ id: String) {
        guard let entry = entries.first(where: { $0.command.id == id }), let action = entry.item.action else { return }
        NSApp.sendAction(action, to: entry.receiver, from: entry.item)
    }

    /// Menus whose entries are content (visited pages, bookmarks, windows): only their
    /// commands with a shortcut are listed, not every page in them.
    private static let contentMenus: Set<String> = ["History", "Bookmarks", "Window"]

    private mutating func collect(_ menu: NSMenu, path: String, prefix: String, controller: BrowserWindowController,
                                  excluded: Set<Selector>, listsOnlyShortcuts: Bool) {
        menu.delegate?.menuNeedsUpdate?(menu)
        for item in menu.items where !item.isHidden && !item.isSeparatorItem {
            if let submenu = item.submenu {
                // A submenu's items read with its name: "Move to Session ▸ Work".
                collect(submenu, path: path, prefix: prefix + item.title + " ▸ ", controller: controller,
                        excluded: excluded, listsOnlyShortcuts: listsOnlyShortcuts)
                continue
            }
            if listsOnlyShortcuts, item.keyEquivalent.isEmpty { continue }
            guard let action = item.action, !item.title.isEmpty, !excluded.contains(action),
                  let receiver = Self.receiver(for: item, action: action, controller: controller),
                  Self.validate(item, receiver: receiver) else { continue }
            let keys = item.keyEquivalent.isEmpty ? [] : ShortcutCatalog.glyphs(key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask)
            let id = "\(path)/\(item.title)/\(entries.count)"
            entries.append(Entry(command: PaletteCommand(id: id, title: prefix + item.title, menu: path, keys: keys),
                                 item: item, receiver: receiver))
        }
    }

    private static func receiver(for item: NSMenuItem, action: Selector, controller: BrowserWindowController) -> AnyObject? {
        if let target = item.target { return target }
        if controller.responds(to: action) { return controller }
        return NSApp.target(forAction: action, to: nil, from: item) as AnyObject?
    }

    private static func validate(_ item: NSMenuItem, receiver: AnyObject) -> Bool {
        if let validator = receiver as? NSMenuItemValidation { return validator.validateMenuItem(item) }
        if let validator = receiver as? NSUserInterfaceValidations { return validator.validateUserInterfaceItem(item) }
        return true
    }
}
