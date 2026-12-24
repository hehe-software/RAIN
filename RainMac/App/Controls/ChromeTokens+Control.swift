// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

extension ChromeTokens {
    /// Every control Rain draws over the page, the tab overview or the window frame reads
    /// these (`mac-controls` D2). Windows, sheets and popovers keep stock controls.
    enum Control {
        // Radius. A bar and its buttons are capsules (height ÷ 2); an inner corner nests in its
        // outer one.
        static let radiusKey: CGFloat = 5
        static let radius: CGFloat = Arc.rowRadius
        static let radiusField: CGFloat = Arc.fieldRadius
        static let radiusPanel: CGFloat = 16

        // Height.
        static let small: CGFloat = 24
        static let regular: CGFloat = 28
        static let listRow: CGFloat = 32
        /// A list row with a second line under its title (a saved login and its site).
        static let listRowDouble: CGFloat = 40
        static let bar: CGFloat = 40

        // Spacing: 28 nests in 40 with 6 on every side.
        static let barInset: CGFloat = (bar - regular) / 2
        /// Before a bar's leading label ("4 tabs").
        static let labelInset: CGFloat = 16
        static let gap: CGFloat = 6
        /// A text button's padding before its title (and after it, when it shows no key).
        static let titlePadding: CGFloat = 12
        /// A chip's padding before its label.
        static let padChip: CGFloat = 10

        // Type.
        static let fontField: CGFloat = Arc.fieldFont
        static let fontLabel: CGFloat = 13
        static let fontDetail: CGFloat = 12
        static let fontCaption: CGFloat = 11
        static let disabledAlpha: CGFloat = Arc.doorDisabledAlpha

        enum Wash { case rest, hover, pressed }

        /// Ink at an alpha, for a control on a material or the card: rest, hover, and pressed
        /// (also selected).
        static func wash(_ step: Wash, dark: Bool) -> NSColor {
            let alpha: CGFloat = switch step {
            case .rest: dark ? 0.08 : 0.06
            case .hover: dark ? 0.12 : 0.09
            case .pressed: dark ? 0.20 : 0.16
            }
            return Arc.ink.color(dark: dark).withAlphaComponent(alpha)
        }

        // Keycap (`mac-controls` D5): the quiet style, for buttons and footers.
        static let keyHeight: CGFloat = 18
        static let keyPadding: CGFloat = 5
        /// The keycap's inset from the end of the button that shows it.
        static let keyInset: CGFloat = (regular - keyHeight) / 2
        static func keyFill(dark: Bool) -> NSColor { Arc.ink.color(dark: dark).withAlphaComponent(dark ? 0.10 : 0.07) }
        static var keyFont: NSFont {
            let base = NSFont.systemFont(ofSize: 11, weight: .semibold)
            return base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 11) } ?? base
        }

        // Motion: Search's give on a press, and a bar's rise as it arrives.
        static let pressScale: CGFloat = 0.97
        static let barRise: CGFloat = 8
    }
}
