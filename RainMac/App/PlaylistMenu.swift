// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// File menu entry for the current tab. Private windows stay disabled:
/// an item added from one would remain after the window closes.
@MainActor
final class PlaylistMenu: NSObject, NSUserInterfaceValidations {
    static let shared = PlaylistMenu()

    /// Resolved flags. Tests replace this so a machine config cannot change enablement.
    static var flags: () -> PlaylistSettings = { RainConfiguration.playlistFlags() }

    static func install(into menu: NSMenu) {
        let item = NSMenuItem(
            title: "Add to Playlist",
            action: #selector(addToPlaylist(_:)),
            keyEquivalent: ""
        )
        item.target = shared
        menu.addItem(.separator())
        menu.addItem(item)
    }

    /// Window menu entry. Shortcut is ⌥⌘P. ⇧⌘P is Page Setup and ⌃⌘P is Pin Tab.
    static func installWindowItem(into menu: NSMenu, target: AnyObject) {
        let item = NSMenuItem(
            title: "Playlist",
            action: #selector(AppDelegate.showPlaylist(_:)),
            keyEquivalent: "p"
        )
        item.keyEquivalentModifierMask = [.command, .option]
        item.target = target
        menu.addItem(item)
    }

    /// Key-window lookup. Tests replace this when the host cannot become the foreground app.
    static var sessionProvider: () -> BrowserSession? = { keySession }

    /// Enabled only for a normal window whose current document has eligible media.
    static var canAdd: Bool {
        guard flags().enabled, let session = sessionProvider(), !session.isPrivate else { return false }
        return session.playlistCandidate != nil
    }

    private static var keySession: BrowserSession? {
        BrowserImportPrivacy.owningController(from: NSApp.keyWindow)?.session
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(addToPlaylist(_:)) && Self.canAdd
    }

    @objc func addToPlaylist(_ sender: Any?) {
        guard Self.canAdd, let session = Self.keySession else { return }
        Task { @MainActor in
            // The free limit is an add-flow error, not a permanent footer in the
            // Playlist window (F50/Q6).
            guard await session.addDetectedMediaToPlaylist() == .limitReached else { return }
            let alert = NSAlert()
            alert.messageText = "Playlist is full"
            alert.informativeText = "The Playlist holds up to \(PlaylistLibrary.freeItemLimit) videos. Remove one to add another."
            alert.alertStyle = .informational
            if let window = NSApp.keyWindow {
                alert.beginSheetModal(for: window, completionHandler: nil)
            } else {
                alert.runModal()
            }
        }
    }
}
