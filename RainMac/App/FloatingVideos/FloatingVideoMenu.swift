// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// View ▸ Float Video (⌃⌥⌘P): floats the selected tab's video, or returns it. The Command
/// Palette lists it as it lists every menu command. With a floating panel key, the command
/// returns that panel's video.
@MainActor
final class FloatingVideoMenu: NSObject, NSMenuItemValidation {
    static let shared = FloatingVideoMenu()

    func install(into menu: NSMenu) {
        let item = NSMenuItem(title: "Float Video", action: #selector(toggleFloatingVideo(_:)), keyEquivalent: "p")
        item.keyEquivalentModifierMask = [.control, .option, .command]
        item.target = self
        item.identifier = NSUserInterfaceItemIdentifier("view.floatVideo")
        menu.addItem(item)
    }

    private var controller: BrowserWindowController? {
        BrowserImportPrivacy.owningController(from: NSApp.keyWindow)
            ?? BrowserImportPrivacy.owningController(from: NSApp.mainWindow)
    }

    private var session: BrowserSession? {
        if let panel = NSApp.keyWindow as? FloatingVideoPanel,
           let session = FloatingVideos.shared.entries.first(where: { $0.panel === panel })?.session {
            return session
        }
        return controller?.session
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let session else {
            menuItem.title = "Float Video"
            return false
        }
        menuItem.title = session.floatingVideo != nil ? "Return Video to Tab" : "Float Video"
        return FloatingVideos.shared.offersFloat(for: session)
    }

    @objc func toggleFloatingVideo(_ sender: Any?) {
        guard let session, FloatingVideos.shared.offersFloat(for: session) else { return }
        let id = session.id
        let control = controller?.sidebarMediaControl
        FloatingVideos.shared.toggle(session) { [weak control] in control?.onGoToTab?(id) }
    }
}
