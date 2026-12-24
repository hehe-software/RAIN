// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Fixed color and symbol choices for a space or a profile. Names are the strings stored
/// on `browserProfile` and `spaceAppearance`.
enum SpacePalette {
    /// A lighter rose keeps Pink distinct from the warm system Red at swatch size.
    static let rose = NSColor(srgbRed: 0.94, green: 0.48, blue: 0.69, alpha: 1)

    static let defaultSymbol = "square.grid.2x2"
    static let defaultColor = "blue"

    static let colors: [(name: String, title: String)] = [
        ("blue", "Blue"),
        ("purple", "Purple"),
        ("pink", "Pink"),
        ("red", "Red"),
        ("orange", "Orange"),
        ("yellow", "Yellow"),
        ("green", "Green"),
        ("gray", "Gray"),
    ]

    static let symbols: [(name: String, title: String)] = [
        ("square.grid.2x2", "Grid"),
        ("book.fill", "Book"),
        ("briefcase.fill", "Briefcase"),
        ("star.fill", "Star"),
        ("heart.fill", "Heart"),
        ("house.fill", "Home"),
        ("person.fill", "Person"),
        ("folder.fill", "Folder"),
        ("tray.fill", "Tray"),
        ("bookmark.fill", "Bookmark"),
        ("graduationcap.fill", "Study"),
        ("lightbulb.fill", "Idea"),
        ("music.note", "Music"),
        ("airplane", "Travel"),
        ("cart.fill", "Cart"),
        ("gamecontroller.fill", "Game"),
        ("leaf.fill", "Leaf"),
        ("flame.fill", "Flame"),
        ("moon.fill", "Moon"),
        ("sun.max.fill", "Sun"),
        ("cloud.fill", "Cloud"),
        ("bolt.fill", "Bolt"),
        ("paintbrush.fill", "Paint"),
        ("wrench.fill", "Wrench"),
    ]

    static func title(forColor name: String) -> String {
        colors.first { $0.name == name }?.title ?? "Blue"
    }

    static func title(forSymbol name: String) -> String {
        symbols.first { $0.name == name }?.title ?? "Grid"
    }
}

/// Shared sidebar insets so the address field, essentials, header icon, and tab favicons
/// share one leading edge.
enum SidebarMetrics {
    static let contentInset: CGFloat = ChromeTokens.gutter
    static let iconLeading: CGFloat = ChromeTokens.gutter
}

/// Pasteboard type for dragging a sidebar tab onto a footer space.
enum TabDrag {
    static let pasteboardType = NSPasteboard.PasteboardType("hehe.software.rain.mac.tab")
}

/// Pasteboard type for dragging a folder by its heading (mac-sidebar-folders F9).
enum FolderDrag {
    static let pasteboardType = NSPasteboard.PasteboardType("hehe.software.rain.mac.folder")
}

/// `NSMenuItem.representedObject` for a space command. `SpaceKey` is not a class.
final class SpaceMenuToken: NSObject {
    let space: SpaceKey
    let tabID: UUID?

    init(_ space: SpaceKey, tabID: UUID? = nil) {
        self.tabID = tabID
        self.space = space
    }
}
