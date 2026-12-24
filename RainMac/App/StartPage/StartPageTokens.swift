// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The New Tab page's measures (`mac-new-tab-page` design D2, D7, D16).
enum NewTabTokens {
    /// The docked field's top edge, below the card's top.
    static let fieldTop: CGFloat = 40
    /// The field slot plus the gap before the first section.
    static var contentTop: CGFloat { fieldTop + ChromeTokens.Arc.fieldHeight + 32 }
    static let column: CGFloat = 960
    /// A pane this wide takes the wider column (`mac-start-page-look`): 960 pt is a strip in it.
    static let wideWidth: CGFloat = 1400
    static let wideColumn: CGFloat = 1200
    static func column(in width: CGFloat) -> CGFloat { width >= wideWidth ? wideColumn : column }
    static let side: CGFloat = 40
    static let narrowSide: CGFloat = 16
    /// Below this pane width the page uses compact Rows (D7).
    static let narrowWidth: CGFloat = 720
    /// Sections stand apart as a title and its shelf, not as rows of one list
    /// (`mac-start-page-look`; they were 32 apart under 15 pt headers).
    static let sectionGap: CGFloat = 44
    static let narrowSectionGap: CGFloat = 28
    static let headerGap: CGFloat = 14
    static let headerSize: CGFloat = 22
    static let narrowHeaderSize: CGFloat = 17
    static let countSize: CGFloat = 12
    static let body: CGFloat = 13
    static let secondary: CGFloat = 12
    /// The Edit Page button in the page's corner.
    static let editButton: CGFloat = 28
    static let editInset: CGFloat = 16
    static let gridGap: CGFloat = 16
    static let gridRadius: CGFloat = 12
    static let gridPadding: CGFloat = 14
    static let gridHairline: CGFloat = 0.06
    static let tileRadius: CGFloat = 10
    static let tileGap: CGFloat = 12
    static let serverTileHeight: CGFloat = 64
    static let serverIcon: CGFloat = 40
    /// A Reading List cell: a square picture leading, the title and the site beside it.
    static let readingCell: CGFloat = 72
    static let readingGap: CGFloat = 20
    /// How many items a section holds at each size (`mac-start-page-look`); the keyboard's
    /// order reads the same numbers.
    static func tiles(_ size: StartPageSize) -> Int { size == .small ? 8 : size == .medium ? 16 : 32 }
    static func readingItems(_ size: StartPageSize) -> Int { size == .small ? 2 : size == .medium ? 4 : 8 }
    /// Playlist's cards: one, two or three rows of four.
    static func shelfItems(_ size: StartPageSize) -> Int { size == .small ? 4 : size == .medium ? 8 : 12 }
    static let shelfCardGap: CGFloat = 20
    static let shelfGap: CGFloat = 12
    static let readingPicture = CGSize(width: 112, height: 70)
    static let pictureRadius: CGFloat = 8
    /// The page's opacity while the field holds text (the 74 % cover's level), and under
    /// Reduce Transparency (D3, D16).
    static let dim: CGFloat = 0.26
    static let dimReduced: CGFloat = 0.08
    /// Increase Contrast: outlines on tiles and cards (D16).
    static let contrastOutline: CGFloat = 0.24
    /// Grounds on the card (white level, light / dark): a Grid card, a tile or row surface,
    /// and the edit gallery's raised panel. One step apart so a tile reads inside a card.
    static let cardGround = ChromeTokens.Arc.Grey(light: 0.965, dark: 0.135)
    static let tileGround = ChromeTokens.Arc.Grey(light: 0.94, dark: 0.165)
    /// The fade under the docked field (D2): content is hidden above the field's bottom
    /// and fully shown this far below it.
    static let edgeFade: CGFloat = 16
    /// The sections' viewport starts at the docked field's bottom edge.
    static var scrollTop: CGFloat { fieldTop + ChromeTokens.Arc.fieldHeight }
}
