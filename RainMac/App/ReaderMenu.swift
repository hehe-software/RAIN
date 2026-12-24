// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// View menu commands for Reader and per-site text size.
/// Show Reader is enabled only when the selected page is readerable, or while Reader is open.
@MainActor
final class ReaderMenu: NSObject, NSUserInterfaceValidations {
    static let shared = ReaderMenu()

    func install(into menu: NSMenu) {
        guard !menu.items.contains(where: { $0.action == #selector(toggleReader(_:)) }) else { return }
        menu.addItem(item("Show Reader", #selector(toggleReader(_:)), "r", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item("Zoom In", #selector(zoomIn(_:)), "+"))
        // ⌘= (no Shift). Hidden so the menu shows one Zoom In. The key equivalent still fires.
        let zoomInEquals = item("Zoom In", #selector(zoomIn(_:)), "=")
        zoomInEquals.isAlternate = true
        zoomInEquals.isHidden = true
        zoomInEquals.allowsKeyEquivalentWhenHidden = true
        menu.addItem(zoomInEquals)
        menu.addItem(item("Zoom Out", #selector(zoomOut(_:)), "-"))
        menu.addItem(item("Actual Size", #selector(actualSize(_:)), "0"))
        menu.addItem(.separator())
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        guard let session = Self.selectedSession() else { return false }
        switch item.action {
        case #selector(toggleReader(_:)):
            let showing = session.readerAvailability.isShowing
            if let menuItem = item as? NSMenuItem {
                menuItem.title = showing ? "Hide Reader" : "Show Reader"
            }
            return showing || session.readerAvailability.isReaderable
        case #selector(zoomIn(_:)):
            return session.canZoomIn
        case #selector(zoomOut(_:)):
            return session.canZoomOut
        case #selector(actualSize(_:)):
            return session.canAdjustPageZoom
        default:
            return false
        }
    }

    @objc private func toggleReader(_ sender: Any?) {
        guard let session = Self.selectedSession() else { return }
        if session.readerAvailability.isShowing {
            session.hideReader()
        } else {
            session.showReader()
        }
    }

    @objc private func zoomIn(_ sender: Any?) {
        Self.selectedSession()?.zoomIn()
    }

    @objc private func zoomOut(_ sender: Any?) {
        Self.selectedSession()?.zoomOut()
    }

    @objc private func actualSize(_ sender: Any?) {
        Self.selectedSession()?.actualSize()
    }

    /// Tests point the menu at a session without requiring the host app to be the key app.
    static var sessionForTesting: BrowserSession?

    /// The key browser window, walking from a child overlay up to its parent.
    static func selectedSession() -> BrowserSession? {
        if let sessionForTesting { return sessionForTesting }
        var window = NSApp.keyWindow
        while let current = window {
            if let controller = current.windowController as? BrowserWindowController {
                return controller.session
            }
            if let session = LiveBrowserSessions.session(in: current) {
                return session
            }
            window = current.parent
        }
        return nil
    }

    private func item(
        _ title: String,
        _ action: Selector,
        _ key: String,
        _ modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        return item
    }
}
