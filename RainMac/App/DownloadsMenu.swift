// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Window menu entry for the downloads list. Shortcut is ⌥⌘L.
enum DownloadsMenu {
    static func install(into menu: NSMenu, target: AnyObject) {
        let item = NSMenuItem(
            title: "Downloads",
            action: #selector(AppDelegate.showDownloads(_:)),
            keyEquivalent: "l"
        )
        item.keyEquivalentModifierMask = [.command, .option]
        item.target = target
        menu.addItem(item)
    }
}
