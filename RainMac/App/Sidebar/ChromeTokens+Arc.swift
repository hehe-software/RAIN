// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

extension ChromeTokens {
    /// Rain's chrome: a flush neutral sidebar column on the window frame (`mac-card-chrome`
    /// D9, values measured from Search's `Design.swift`, `Side.swift` and `TabBar.swift`).
    enum Arc {
        // Window
        static let windowMinSize = NSSize(width: 800, height: 500)
        /// The titlebar accessory's row: it keeps AppKit's titlebar tall enough for the lights
        /// in the sidebar's band, and forwards titlebar clicks to Rain's views under it.
        static let controlsRow: CGFloat = 48
        static let lightsSize: CGFloat = 14
        static let sidebarDefault: CGFloat = 232
        static let sidebarWindowSlack: CGFloat = 420

        // The page card (`mac-card-chrome` D1, D9): in a frame of window ground.
        /// The frame around the card; 0 on a docked sidebar's side (the column's padding is the gap).
        static let cardFrame: CGFloat = 8
        static let cardRadius: CGFloat = 10
        /// The card's 1 pt hairline: ink at this alpha.
        static let cardHairlineAlpha: CGFloat = 0.08
        static let cardShadowOpacity: Float = 0.07
        static let cardShadowRadius: CGFloat = 6
        static let cardShadowOffset = CGSize(width: 0, height: -1)

        /// A neutral grey by white level, light / dark: as one dynamic colour and resolved.
        struct Grey: Sendable {
            let light: CGFloat
            let dark: CGFloat
            func color(dark isDark: Bool) -> NSColor { NSColor(white: isDark ? dark : light, alpha: 1) }
            var dynamic: NSColor {
                NSColor(name: nil) { appearance in
                    color(dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
                }
            }
        }
        /// The window frame and the sidebar column on it.
        static let frame = Grey(light: 0.955, dark: 0.075)
        static let ink = Grey(light: 0.09, dark: 0.93)
        static let muted = Grey(light: 0.55, dark: 0.58)
        static let hairline = Grey(light: 0.91, dark: 0.20)
        /// The live row's wash and the hover wash on the column.
        static let rowWash = Grey(light: 0.895, dark: 0.155)
        static let rowHoverWash = Grey(light: 0.915, dark: 0.13)
        /// The current row (`mac-tab-selection` D1): lifted off the column, the page card's white
        /// in light, a clearly lighter grey in dark, with an edge and a soft shadow.
        static let rowCurrent = Grey(light: 1.0, dark: 0.215)
        static let rowCurrentContrast = Grey(light: 1.0, dark: 0.25)
        /// Extra rows of a multi-selection: flat, between hover and current in both appearances.
        static let rowPicked = Grey(light: 0.885, dark: 0.17)
        static let tile = Grey(light: 0.925, dark: 0.115)
        static let tileLive = Grey(light: 0.86, dark: 0.19)
        /// The ground behind the sidebar and around the page: the frame.
        static let windowGround = frame.dynamic
        /// The card's ground: a blank New Tab and the address field's fill.
        static let cardGround = Grey(light: 1.0, dark: 0.11)

        // The address field (`mac-card-chrome` D4), measured from Search's `Omnibox.swift`.
        static let fieldWidth: CGFloat = 560
        /// Narrower panes keep this margin on each side.
        static let fieldMargin: CGFloat = 14
        static let fieldHeight: CGFloat = 50
        static let fieldRadius: CGFloat = 14
        /// The field's centre sits this far above the pane's: dead centre reads low.
        static let fieldLift: CGFloat = 30
        static let fieldPadding: CGFloat = 18
        static let fieldFont: CGFloat = 15
        static let fieldGlyph: CGFloat = 14
        static let fieldControl: CGFloat = 26
        static let fieldShadowOpacity: Float = 0.06
        static let fieldShadowRadius: CGFloat = 24
        static let fieldShadowY: CGFloat = 8
        /// The cover over a loaded page while the field is raised: its ground at this alpha.
        static let fieldCoverAlpha: CGFloat = 0.74
        /// The resting field's breath: ink shadow, slow scale and fade (Search's `Breath`).
        static let breathOpacity: Float = 0.07
        static let breathRadius: CGFloat = 26
        static let breathCorner: CGFloat = 26
        static let breathScale: ClosedRange<CGFloat> = 0.97...1.03
        static let breathFadeFrom: Float = 0.65
        static let breathPeriod: TimeInterval = 2.6
        static let privateNoteGap: CGFloat = 14

        // Sidebar column
        static let columnPadding: CGFloat = 10
        /// Peeking over the page: a soft shadow on the column's inner edge.
        static let peekShadowOpacity: Float = 0.14
        static let peekShadowRadius: CGFloat = 20

        // Top band: the lights and back, forward and reload.
        static let bandHeight: CGFloat = 52
        /// Lights centres from the column's outer corner (Search's `Lights.centre`, AppKit's pitch).
        static let bandLightsCenterX: [CGFloat] = [26, 49, 72]
        static let bandLightsCenterY = bandHeight / 2
        /// Where the doors start, after the column padding; they give way in a narrow
        /// column down to `doorsMinLead`, just right of the lights.
        static let doorsLead: CGFloat = 80
        static let doorsMinLead: CGFloat = 70
        static let door: CGFloat = 26
        static let doorGap: CGFloat = 4
        static let doorGlyph: CGFloat = 11
        static let doorDisabledAlpha: CGFloat = 0.3

        // The Library's header row
        static let strip: CGFloat = 48
        static let stripHit: CGFloat = 28

        // Sidebar rows, measured against Arc's at 2×: a 36 pt wash on a 41 pt pitch, a 16 pt mark at x 18,
        // a 14 pt title at x 44, the close glyph centred 18 pt in from the wash's end.
        static let rowHeight: CGFloat = 36
        static let rowGap: CGFloat = 5
        static let rowInset: CGFloat = columnPadding
        static let rowRadius: CGFloat = 9
        /// How far the system focus ring draws past its mask (measured on macOS 26). A list
        /// keeps this much room inside its clip above its first row and below its last, so a
        /// focused row's ring isn't cut.
        static let focusRingReach: CGFloat = 3
        /// The gap from the session header to the first row, the list's own room included.
        static let headerToRows: CGFloat = 4
        /// From the column's edge: the wash's inset, 8 leading padding, a 16 pt mark, 10 to the title.
        static let rowIconX: CGFloat = rowInset + 8
        static let rowFavicon: CGFloat = 16
        static let rowTextX: CGFloat = rowIconX + rowFavicon + 10
        static let rowFontSize: CGFloat = 14
        /// The second line, a local server's host and port, in muted ink.
        static let rowLineFontSize: CGFloat = 11
        static let rowControlHit: CGFloat = 20
        static let rowCloseGlyph: CGFloat = 12
        /// The close glyph's centre, in from the wash's trailing end.
        static let rowCloseInset: CGFloat = 18
        /// A title runs to this far from the wash's end while its row shows no control.
        static let rowTitleTrail: CGFloat = 12
        static let closeInk = Grey(light: 0.38, dark: 0.75)
        static let newTabGlyph: CGFloat = doorGlyph
        static let headerRow: CGFloat = 24
        static let headerTextX: CGFloat = rowIconX
        static let headerFontSize: CGFloat = rowFontSize

        // Pinned tiles
        static let tileHeight: CGFloat = 34
        static let tileGap: CGFloat = 8
        static let tileMaxColumns = 4
        static let tileFavicon: CGFloat = 16
        static let tileRadius: CGFloat = 9

        // Footer
        static let footerHeight: CGFloat = 44
        /// The band's glyph size, in muted ink.
        static let footerGlyph: CGFloat = doorGlyph + 1
        static let footerGlyphCenterX: CGFloat = columnPadding + door / 2
        static let createGlyph: CGFloat = doorGlyph + 1
        static let dotCurrent: CGFloat = 8
        static let dotOther: CGFloat = 4
        static let dotPitch: CGFloat = 10
        static let dotHit = NSSize(width: 10, height: 24)

        // Library cards
        static let libraryCard = NSSize(width: 168, height: 132)
        static let libraryCardGap: CGFloat = 16
        static let libraryMargin: CGFloat = 24
        static let libraryPreviewHeight: CGFloat = 64
        static let libraryCardRadius: CGFloat = 10

        // Fills use the drawing appearance.
        static func rowSelection(dark: Bool) -> NSColor { rowWash.color(dark: dark) }
        static func rowSelectionShadow(dark: Bool) -> NSShadow? { nil }
        /// The current row's fill, edge and shadow (`mac-tab-selection` D1). Increase Contrast
        /// strengthens the edge to 1 pt of label ink and lightens the dark fill.
        static func rowCurrentFill(dark: Bool, contrast: Bool) -> NSColor {
            (contrast ? rowCurrentContrast : rowCurrent).color(dark: dark)
        }
        static func rowCurrentEdge(dark: Bool, contrast: Bool) -> (color: NSColor, width: CGFloat) {
            if contrast { return ((dark ? NSColor.white : .black).withAlphaComponent(0.45), 1) }
            return (dark ? NSColor.white.withAlphaComponent(0.06) : NSColor.black.withAlphaComponent(0.07), 0.5)
        }
        static func rowPickedEdge(contrast: Bool, dark: Bool) -> (color: NSColor, width: CGFloat)? {
            contrast ? ((dark ? NSColor.white : .black).withAlphaComponent(0.25), 1) : nil
        }
        static func rowCurrentShadow(dark: Bool) -> NSShadow {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.40 : 0.10)
            shadow.shadowBlurRadius = 3
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            return shadow
        }
        static func rowHover(dark: Bool) -> NSColor { rowHoverWash.color(dark: dark) }
        static func tileRest(dark: Bool) -> NSColor { tile.color(dark: dark) }
        static func dot(current: Bool, dark: Bool) -> NSColor { (dark ? NSColor.white : .black).withAlphaComponent(current ? 0.50 : 0.20) }
        static func libraryCardFill(dark: Bool) -> NSColor { (dark ? NSColor.white : .black).withAlphaComponent(dark ? 0.06 : 0.04) }
        /// The card's own ground under native pages (start page, errors, Library): the card
        /// ground (`mac-card-chrome` D9), lighter than the frame in dark so the card's edge reads.
        static func pageGround(dark: Bool) -> NSColor { cardGround.color(dark: dark) }
        /// `pageGround` as one dynamic color, for SwiftUI pages drawn by Rain (error and
        /// unloaded pages) so every native page shares the start page's ground.
        static let pageGroundColor = NSColor(name: "RainPageGround") { appearance in
            pageGround(dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        }
    }
}

extension SpaceTint {
    /// Opaque space ground with fixed brightness and saturation, subdued for near-gray colors.
    static func ground(_ color: NSColor, dark: Bool) -> NSColor {
        guard let rgb = color.usingColorSpace(.sRGB) ?? NSColor.systemBlue.usingColorSpace(.sRGB) else {
            return dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.97, alpha: 1)
        }
        let saturation: CGFloat = rgb.saturationComponent < 0.08 ? (dark ? 0.04 : 0.02) : (dark ? 0.30 : 0.10)
        return NSColor(hue: rgb.hueComponent, saturation: saturation, brightness: dark ? 0.28 : 0.97, alpha: 1)
    }
}
